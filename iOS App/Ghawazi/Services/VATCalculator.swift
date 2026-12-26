// Task 122 — VAT tracking (Premium). Deterministic Oman 5% VAT arithmetic on integer minor units.
//
// Oman levies a standard 5% VAT (Royal Decree 121/2020). This is a *deterministic* calculation — no AI,
// no network — so it lives in a pure value type that the free tier could compute too; the Premium gate is
// applied by the caller (the Business section in Settings/Reports), not baked into the maths, so the
// numbers stay testable in isolation.
//
// MONEY DISCIPLINE
//  • All amounts are integer minor units in a single `Currency` (OMR = 3 decimals = 1000 baisa). The rate
//    is expressed in BASIS POINTS (5% = 500 bp) so it is itself an integer — no Double anywhere — and the
//    arithmetic rounds half-up explicitly. Floating-point VAT on money would drift; finance can't tolerate
//    that (see `Money`).
//  • Two views of the same sale, because bank messages give you one or the other:
//      - EXCLUSIVE: the amount is net (pre-VAT); VAT is added on top.   gross = net + net*rate
//      - INCLUSIVE: the amount already contains VAT (a normal receipt total); we extract the VAT portion.
//        net = round(gross / (1+rate)),  vat = gross − net   (so net+vat == gross exactly, no lost baisa)
//  • Same-currency only, mirroring `Money`'s no-implicit-FX rule.
import Foundation

/// A VAT rate as integer basis points (1% = 100 bp). Oman standard is 5% = 500 bp. Kept as an integer so
/// the whole calculation is exact integer arithmetic.
public struct VATRate: Hashable, Sendable, Codable {
    /// Basis points (e.g. 500 == 5%). Clamped to ≥ 0.
    public let basisPoints: Int

    public init(basisPoints: Int) {
        self.basisPoints = Swift.max(0, basisPoints)
    }

    /// Oman standard rate (5%).
    public static let omanStandard = VATRate(basisPoints: 500)
    /// Zero-rated / exempt supplies (0%).
    public static let zero = VATRate(basisPoints: 0)

    /// Build from a whole-or-fractional percent (e.g. `5` → 500 bp, `2.5` → 250 bp). Rounds to the nearest
    /// basis point. Convenience for a settings field; the canonical store is `basisPoints`.
    public init(percent: Double) {
        self.init(basisPoints: Int((percent * 100).rounded()))
    }

    /// The rate as a percent value for display (500 bp → 5.0).
    public var percent: Double { Double(basisPoints) / 100 }
}

/// A VAT breakdown of one amount: the net (pre-VAT), the VAT portion, and the gross (VAT-inclusive). All
/// three are `Money` in the SAME currency and satisfy `net + vat == gross` exactly (no lost minor units).
public struct VATBreakdown: Hashable, Sendable {
    public let net: Money
    public let vat: Money
    public let gross: Money
    public let rate: VATRate

    public init(net: Money, vat: Money, gross: Money, rate: VATRate) {
        self.net = net
        self.vat = vat
        self.gross = gross
        self.rate = rate
    }

    public var currency: Currency { gross.currency }
}

/// Pure, deterministic VAT arithmetic on integer minor units. Stateless — pass the amount + rate, get a
/// breakdown back. Trivially unit-testable and reusable on Android.
public struct VATCalculator: Sendable {

    public init() {}

    /// Round-half-up division of `a / b` for non-negative integers (b > 0). Half-up is the convention tax
    /// authorities expect for VAT and keeps the calculation symmetric with manual receipts.
    ///
    /// M-08: `Swift.abs(Int64.min)` traps and the old `absA + absB / 2` rounding add could overflow at
    /// the extreme. Work in `UInt64` magnitudes with the overflow-free `r >= b − r` half-up test (the
    /// M-05 pattern) so no input can trap the divide itself.
    static func divideRoundingHalfUp(_ a: Int64, _ b: Int64) -> Int64 {
        guard b != 0 else { return 0 }
        let negative = (a < 0) != (b < 0)
        let absA = a.magnitude, absB = b.magnitude
        var q = absA / absB
        let r = absA % absB
        if r >= absB - r { q += 1 }   // 2r ≥ b ⟺ r ≥ b − r, computed without doubling r
        let clamped = q > UInt64(Int64.max) ? Int64.max : Int64(q)
        return negative ? -clamped : clamped
    }

    /// M-08 — the FX-12 pattern (`ForeignFeeService`): `amount × factor / divisor` rounded half-up,
    /// never trapping. Fast path is a checked `Int64` multiply; on overflow the numerator is recomputed
    /// in 128 bits and divided via `FXConverter.roundedDivide128`, saturating at `±Int64.max` if even
    /// the 128-bit quotient can't fit. The VAT summary runs over every business transaction, so a
    /// single absurd/corrupt amount must degrade, never crash.
    static func multiplyDivideRoundingHalfUp(_ amount: Int64, by factor: Int64, dividedBy divisor: Int64) -> Int64 {
        guard divisor != 0 else { return 0 }
        let (product, overflow) = amount.multipliedReportingOverflow(by: factor)
        if !overflow { return divideRoundingHalfUp(product, divisor) }
        let negative = ((amount < 0) != (factor < 0)) != (divisor < 0)
        let (hi, lo) = amount.magnitude.multipliedFullWidth(by: factor.magnitude)
        let magnitude: Int64
        if let q = FXConverter.roundedDivide128(high: hi, low: lo, by: divisor.magnitude), q <= UInt64(Int64.max) {
            magnitude = Int64(q)
        } else {
            magnitude = Int64.max
        }
        return negative ? -magnitude : magnitude
    }

    /// Treat `amount` as the NET (VAT-exclusive) figure and add VAT on top.
    ///   vat   = round(net * rate)
    ///   gross = net + vat
    public func addingVAT(toNet net: Money, rate: VATRate = .omanStandard) -> VATBreakdown {
        // M-08: overflow-safe multiply (FX-12 pattern) — `net × bps` was an unguarded Int64 multiply.
        let vatMinor = Self.multiplyDivideRoundingHalfUp(net.amountMinor, by: Int64(rate.basisPoints), dividedBy: 10_000)
        let vat = Money(amountMinor: vatMinor, currency: net.currency)
        // M-08: guard the final add too — with a near-max net the sum can overflow; saturate instead.
        let (grossMinor, grossOverflow) = net.amountMinor.addingReportingOverflow(vatMinor)
        let gross = Money(amountMinor: grossOverflow ? Int64.max : grossMinor, currency: net.currency)
        return VATBreakdown(net: net, vat: vat, gross: gross, rate: rate)
    }

    /// Treat `amount` as the GROSS (VAT-inclusive) figure — a normal receipt total — and extract the VAT.
    ///   net = round(gross * 10000 / (10000 + rate))
    ///   vat = gross − net        (so net + vat == gross exactly; the remainder lands in VAT, never lost)
    public func extractingVAT(fromGross gross: Money, rate: VATRate = .omanStandard) -> VATBreakdown {
        let denom = Int64(10_000 + rate.basisPoints)
        // M-08: overflow-safe multiply (FX-12 pattern) — `gross × 10_000` was an unguarded Int64 multiply.
        let netMinor = Self.multiplyDivideRoundingHalfUp(gross.amountMinor, by: 10_000, dividedBy: denom)
        let net = Money(amountMinor: netMinor, currency: gross.currency)
        let vat = Money(amountMinor: gross.amountMinor - netMinor, currency: gross.currency)
        return VATBreakdown(net: net, vat: vat, gross: gross, rate: rate)
    }

    /// Just the VAT portion of a VAT-inclusive amount (convenience over `extractingVAT`).
    public func vatPortion(ofGross gross: Money, rate: VATRate = .omanStandard) -> Money {
        extractingVAT(fromGross: gross, rate: rate).vat
    }
}

/// A per-currency VAT summary over a set of transactions, for the Business → VAT view and the expense
/// report. Sums input VAT (VAT paid on business purchases — debits) and output VAT (VAT collected on
/// business income — credits) so the user sees their net VAT position at a glance.
///
/// Treats every business transaction's amount as VAT-INCLUSIVE (the bank message records the total
/// charged), extracting the embedded 5% — the realistic Oman case. Single currency in / single summary
/// out, mirroring `ReportingService`'s no-implicit-FX discipline.
public struct VATSummary: Hashable, Sendable {
    public let currency: Currency
    /// VAT embedded in business EXPENSES (debits) — reclaimable input VAT.
    public let inputVAT: Money
    /// VAT embedded in business INCOME (credits) — output VAT owed.
    public let outputVAT: Money
    /// Net VAT position = output − input. Positive ⇒ owed to the tax authority; negative ⇒ refundable.
    public let netVAT: Money
    /// Number of business transactions that contributed.
    public let transactionCount: Int

    public var isEmpty: Bool { transactionCount == 0 }
}

public extension VATCalculator {

    /// Summarize VAT across `transactions` for one `currency`, considering only BUSINESS-scoped rows
    /// (task 121). Debits feed input VAT, credits feed output VAT. An optional `dateRange` scopes to a
    /// filing period (e.g. a quarter).
    func summary(
        currency: Currency,
        transactions: [Transaction],
        rate: VATRate = .omanStandard,
        in dateRange: ClosedRange<Date>? = nil
    ) -> VATSummary {
        var inputMinor: Int64 = 0
        var outputMinor: Int64 = 0
        var count = 0
        for tx in transactions where tx.isBusiness && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) {
            if let range = dateRange, !range.contains(tx.date) { continue }
            let vat = vatPortion(ofGross: tx.amount, rate: rate).amountMinor
            switch tx.direction {
            case .debit:  inputMinor += vat;  count += 1
            case .credit: outputMinor += vat; count += 1
            case .transfer: break   // internal moves carry no VAT — not counted
            }
        }
        return VATSummary(
            currency: currency,
            inputVAT: Money(amountMinor: inputMinor, currency: currency),
            outputVAT: Money(amountMinor: outputMinor, currency: currency),
            netVAT: Money(amountMinor: outputMinor - inputMinor, currency: currency),
            transactionCount: count
        )
    }
}

// MARK: - NF-098 — VAT rate classes (zero-rated / exempt / reverse-charge)
//
// Oman VAT does not apply one flat 5% to every supply. The treatment of a supply changes BOTH the rate
// AND the input-VAT recoverability, and the existing `summary(...)` overstates reclaimable input VAT by
// assuming every business debit carries 5% reclaimable VAT. The treatments that matter for an Oman SME:
//
//   • standard      — 5% applies; input VAT on standard purchases is fully recoverable.
//   • zeroRated     — 0% applies (exports, some food/medicine). No VAT charged, but input VAT on costs of
//                     making zero-rated supplies IS recoverable. Output VAT = 0.
//   • exempt        — outside the VAT charge (e.g. some financial services, bare land). No output VAT, and
//                     input VAT attributable to exempt supplies is NOT recoverable.
//   • reverseCharge — the RECIPIENT self-accounts (imported services). Output and input VAT are both booked
//                     and net to zero for a fully-taxable business — it must not inflate the reclaimable
//                     total, so it is excluded from the simple reclaim figure.
//
// This is a deterministic, offline tax-treatment classification — no AI. The treatment is intended to live
// on `Transaction` (cross-file — see hubNeeds); until that field exists, callers pass a resolver closure so
// this file stays self-contained and the correct-reclaim summary is usable immediately.

/// The VAT treatment of a single supply. Drives the effective rate and whether the embedded input VAT is
/// reclaimable. `standard` is the default so existing call-sites and un-tagged transactions are unchanged.
public enum VATTreatment: String, CaseIterable, Hashable, Sendable, Codable {
    /// Standard-rated 5% supply; input VAT fully recoverable.
    case standard
    /// Zero-rated 0% supply (exports etc.); input VAT on related costs recoverable, output VAT nil.
    case zeroRated
    /// Exempt supply; no output VAT and input VAT NOT recoverable.
    case exempt
    /// Reverse-charge (recipient self-accounts); booked but net-zero, excluded from the reclaim figure.
    case reverseCharge

    /// The effective VAT rate for this treatment, given the jurisdiction's `standard` rate.
    /// Exempt and zero-rated carry no VAT in the price; reverse-charge keeps the standard rate for the
    /// self-accounted figure.
    public func effectiveRate(standard: VATRate = .omanStandard) -> VATRate {
        switch self {
        case .standard, .reverseCharge: return standard
        case .zeroRated, .exempt:       return .zero
        }
    }

    /// Whether input VAT embedded in a purchase under this treatment is reclaimable.
    /// Exempt supplies block recovery; reverse-charge nets to zero so it does not add to the reclaim total.
    public var inputVATIsRecoverable: Bool {
        switch self {
        case .standard, .zeroRated: return true
        case .exempt, .reverseCharge: return false
        }
    }

    /// Short user-facing label (localized; missing key renders the key, no compile break).
    public var displayName: String {
        switch self {
        case .standard:      return String(localized: "vat.treatment.standard")
        case .zeroRated:     return String(localized: "vat.treatment.zeroRated")
        case .exempt:        return String(localized: "vat.treatment.exempt")
        case .reverseCharge: return String(localized: "vat.treatment.reverseCharge")
        }
    }
}

/// A VAT summary that respects per-transaction treatment classes, so reclaimable input VAT is correct
/// (NF-098). Identical shape to `VATSummary` plus a `recoverableInputVAT` figure that excludes input VAT
/// blocked by exempt / reverse-charge treatment. `netVAT` uses the recoverable input figure, since that is
/// what is actually payable to / refundable from the authority.
public struct VATTreatmentSummary: Hashable, Sendable {
    public let currency: Currency
    /// All input VAT embedded in business expenses, regardless of recoverability (for transparency).
    public let inputVAT: Money
    /// Input VAT that is actually reclaimable (excludes exempt + reverse-charge).
    public let recoverableInputVAT: Money
    /// Output VAT collected on standard-rated income.
    public let outputVAT: Money
    /// Net payable = output − recoverable input. Positive ⇒ owed; negative ⇒ refundable.
    public let netVAT: Money
    public let transactionCount: Int

    public var isEmpty: Bool { transactionCount == 0 }
    /// Input VAT that was charged but is NOT reclaimable (the over-statement the flat summary would include).
    public var blockedInputVAT: Money {
        Money(amountMinor: inputVAT.amountMinor - recoverableInputVAT.amountMinor, currency: currency)
    }
}

public extension VATCalculator {

    /// Treatment-aware VAT summary (NF-098). `treatment` resolves each transaction's `VATTreatment`; the
    /// default treats everything as `.standard`, preserving today's behaviour. Output VAT is only booked for
    /// supplies that carry a rate (standard); input VAT is split into total vs. recoverable so the reclaim
    /// figure can't overstate. Same single-currency, business-only, report-excluded discipline as `summary`.
    func treatmentSummary(
        currency: Currency,
        transactions: [Transaction],
        standardRate: VATRate = .omanStandard,
        in dateRange: ClosedRange<Date>? = nil,
        treatment: (Transaction) -> VATTreatment = { _ in .standard }
    ) -> VATTreatmentSummary {
        var inputMinor: Int64 = 0
        var recoverableMinor: Int64 = 0
        var outputMinor: Int64 = 0
        var count = 0
        for tx in transactions where tx.isBusiness && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) {
            if let range = dateRange, !range.contains(tx.date) { continue }
            let t = treatment(tx)
            let vat = vatPortion(ofGross: tx.amount, rate: t.effectiveRate(standard: standardRate)).amountMinor
            switch tx.direction {
            case .debit:
                inputMinor += vat
                if t.inputVATIsRecoverable { recoverableMinor += vat }
                count += 1
            case .credit:
                outputMinor += vat
                count += 1
            case .transfer:
                break   // internal moves carry no VAT — not counted
            }
        }
        return VATTreatmentSummary(
            currency: currency,
            inputVAT: Money(amountMinor: inputMinor, currency: currency),
            recoverableInputVAT: Money(amountMinor: recoverableMinor, currency: currency),
            outputVAT: Money(amountMinor: outputMinor, currency: currency),
            netVAT: Money(amountMinor: outputMinor - recoverableMinor, currency: currency),
            transactionCount: count
        )
    }
}

// MARK: - NF-073 — Filing-period report + 5-box VAT return export
//
// Oman VAT returns are filed QUARTERLY for most taxpayers (the OTA registration assigns the period; the
// common case is calendar quarters). This section derives the four calendar quarters of a year, summarises
// each, and emits the standard 5-box return artifact for the OTA portal as a deterministic CSV. No AI, no
// network — pure arithmetic over the existing `summary` so the figures stay testable. The on-screen layout
// (`UI/Business/VATFilingReportView.swift`) and the `ExpenseReportBuilder` wiring are cross-file (hubNeeds).

/// A single Oman VAT filing period (calendar quarter). `index` is 1…4.
public struct VATFilingPeriod: Hashable, Sendable {
    public let year: Int
    /// 1…4 (Q1 = Jan–Mar … Q4 = Oct–Dec).
    public let quarter: Int
    public let range: ClosedRange<Date>

    public init(year: Int, quarter: Int, range: ClosedRange<Date>) {
        self.year = year
        self.quarter = Swift.min(4, Swift.max(1, quarter))
        self.range = range
    }

    /// "Q1 2026" style label.
    public var label: String { "Q\(quarter) \(year)" }

    /// The four calendar quarters of `year`, using the Gregorian calendar in the given (or current) time
    /// zone. Returned in chronological order. Returns `[]` only if date construction fails (never in practice).
    public static func quarters(of year: Int, timeZone: TimeZone = .current) -> [VATFilingPeriod] {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        var periods: [VATFilingPeriod] = []
        for q in 1...4 {
            let startMonth = (q - 1) * 3 + 1            // 1, 4, 7, 10
            var startComps = DateComponents()
            startComps.year = year; startComps.month = startMonth; startComps.day = 1
            startComps.hour = 0; startComps.minute = 0; startComps.second = 0
            guard let start = cal.date(from: startComps),
                  let nextStart = cal.date(byAdding: .month, value: 3, to: start) else { continue }
            let end = Date(timeIntervalSinceReferenceDate: nextStart.timeIntervalSinceReferenceDate.nextDown)
            periods.append(VATFilingPeriod(year: year, quarter: q, range: start...end))
        }
        return periods
    }

    /// The filing period containing `date`.
    public static func containing(_ date: Date, timeZone: TimeZone = .current) -> VATFilingPeriod? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let year = cal.component(.year, from: date)
        return quarters(of: year, timeZone: timeZone).first { $0.range.contains(date) }
    }
}

/// A per-period filing summary: the period plus its VAT position. Used to lay out the Q1–Q4 report.
public struct VATFilingPeriodReport: Hashable, Sendable {
    public let period: VATFilingPeriod
    public let summary: VATSummary
}

/// The standard Oman 5-box VAT return for one filing period. The five statutory boxes:
///   1. netSales      — total net (VAT-exclusive) value of standard-rated SALES (income).
///   2. outputVAT     — VAT collected on those sales.
///   3. netPurchases  — total net value of PURCHASES (expenses) with reclaimable input VAT.
///   4. inputVAT      — reclaimable input VAT on those purchases.
///   5. netPayable    — outputVAT − inputVAT (positive ⇒ pay the OTA; negative ⇒ refund/credit).
public struct VATReturn: Hashable, Sendable {
    public let period: VATFilingPeriod
    public let currency: Currency
    public let netSales: Money         // box 1
    public let outputVAT: Money        // box 2
    public let netPurchases: Money     // box 3
    public let inputVAT: Money         // box 4 (reclaimable)
    public let netPayable: Money       // box 5

    /// CSV header row for the 5-box export.
    public static let csvHeader = "Box,Description,Amount"

    /// A deterministic, OTA-portal-friendly CSV rendering of the 5 boxes. Amounts use `Money.decimalString`
    /// (OMR 3-decimal, minor-unit exact) — no locale formatting, no Double. Stable line order.
    public var csvString: String {
        var lines = [VATReturn.csvHeader]
        let rows: [(String, String, Money)] = [
            ("1", "Net sales (standard-rated)", netSales),
            ("2", "Output VAT", outputVAT),
            ("3", "Net purchases (reclaimable)", netPurchases),
            ("4", "Input VAT (reclaimable)", inputVAT),
            ("5", "Net VAT payable", netPayable),
        ]
        for (box, desc, money) in rows {
            lines.append("\(box),\(desc),\(money.decimalString)")
        }
        return lines.joined(separator: "\n")
    }
}

public extension VATCalculator {

    /// Per-quarter filing report for `year` (NF-073). One `VATFilingPeriodReport` per calendar quarter,
    /// each summarised over business transactions in that quarter's range. Single currency, mirroring
    /// `summary`'s no-implicit-FX rule.
    func filingPeriodReports(
        year: Int,
        currency: Currency,
        transactions: [Transaction],
        rate: VATRate = .omanStandard,
        timeZone: TimeZone = .current
    ) -> [VATFilingPeriodReport] {
        VATFilingPeriod.quarters(of: year, timeZone: timeZone).map { period in
            VATFilingPeriodReport(
                period: period,
                summary: summary(currency: currency, transactions: transactions, rate: rate, in: period.range)
            )
        }
    }

    /// Build the standard 5-box `VATReturn` for one filing `period` (NF-073). Net figures are derived by
    /// extracting VAT from each business gross amount (the embedded-VAT Oman case): for sales, net = gross −
    /// output VAT; for purchases, net = gross − input VAT, counting only rows whose treatment leaves input
    /// VAT recoverable. `treatment` defaults to `.standard` so behaviour is unchanged without NF-098 wiring.
    func makeReturn(
        for period: VATFilingPeriod,
        currency: Currency,
        transactions: [Transaction],
        standardRate: VATRate = .omanStandard,
        treatment: (Transaction) -> VATTreatment = { _ in .standard }
    ) -> VATReturn {
        var netSalesMinor: Int64 = 0
        var outputMinor: Int64 = 0
        var netPurchasesMinor: Int64 = 0
        var inputMinor: Int64 = 0
        for tx in transactions where tx.isBusiness && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) {
            guard period.range.contains(tx.date) else { continue }
            let t = treatment(tx)
            let breakdown = extractingVAT(fromGross: tx.amount, rate: t.effectiveRate(standard: standardRate))
            switch tx.direction {
            case .credit: // sales / income → output side
                netSalesMinor += breakdown.net.amountMinor
                outputMinor += breakdown.vat.amountMinor
            case .debit:  // purchases / expenses → input side (only reclaimable VAT counts)
                if t.inputVATIsRecoverable {
                    netPurchasesMinor += breakdown.net.amountMinor
                    inputMinor += breakdown.vat.amountMinor
                }
            case .transfer:
                break   // internal moves are out of VAT scope
            }
        }
        return VATReturn(
            period: period,
            currency: currency,
            netSales: Money(amountMinor: netSalesMinor, currency: currency),
            outputVAT: Money(amountMinor: outputMinor, currency: currency),
            netPurchases: Money(amountMinor: netPurchasesMinor, currency: currency),
            inputVAT: Money(amountMinor: inputMinor, currency: currency),
            netPayable: Money(amountMinor: outputMinor - inputMinor, currency: currency)
        )
    }
}
