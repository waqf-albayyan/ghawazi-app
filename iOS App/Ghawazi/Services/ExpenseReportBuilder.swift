// Task 124 — Expense-report export (CSV / PDF). Pure composition over the business-scoped transactions
// (task 121), VAT (task 122), and mileage/per-diem log (task 125): builds an `ExpenseReport` value, then
// renders it as RFC-4180 CSV (always available, offline) or as branded-PDF `StatementContent` (reusing the
// existing flat deep-Omani-green `MonthlyStatementPDFRenderer` — no new renderer, no new capability).
//
// Deterministic + offline: integer minor units throughout, one currency per report (no implicit FX),
// bucketing on `ReportingService.reportCalendar`. The Premium gate is applied by the caller; the builder
// itself is pure so the numbers are testable in isolation.
import Foundation

/// A finished expense report for ONE currency over a date range. Each line is a business EXPENSE (debit),
/// with the embedded VAT extracted; mileage/per-diem entries are appended as their own lines so a single
/// claim document covers both. Income/credits are summarized separately (for the net position) but are not
/// expense lines.
public struct ExpenseReport: Hashable, Sendable {

    public struct Line: Hashable, Sendable, Identifiable {
        public let id: UUID
        public let date: Date
        /// Merchant / payee, or the mileage purpose for a travel line.
        public let payee: String
        public let categoryName: String?
        /// Gross (VAT-inclusive) amount in minor units.
        public let grossMinor: Int64
        /// VAT portion in minor units (0 for mileage/per-diem, which are outside VAT).
        public let vatMinor: Int64
        /// Net (pre-VAT) amount in minor units.
        public let netMinor: Int64
        /// `true` for a mileage/per-diem line (vs a transaction expense).
        public let isTravel: Bool

        public init(id: UUID, date: Date, payee: String, categoryName: String?, grossMinor: Int64, vatMinor: Int64, netMinor: Int64, isTravel: Bool) {
            self.id = id
            self.date = date
            self.payee = payee
            self.categoryName = categoryName
            self.grossMinor = grossMinor
            self.vatMinor = vatMinor
            self.netMinor = netMinor
            self.isTravel = isTravel
        }
    }

    public let currency: Currency
    public let dateRange: ClosedRange<Date>?
    public let lines: [Line]
    /// Sum of all line gross amounts (expenses + travel).
    public let totalGrossMinor: Int64
    /// Sum of all line VAT (reclaimable input VAT).
    public let totalVATMinor: Int64
    /// Sum of all line net amounts.
    public let totalNetMinor: Int64
    /// Business income (credits) in the window — for the net-position summary.
    public let totalIncomeMinor: Int64

    public var totalGross: Money { Money(amountMinor: totalGrossMinor, currency: currency) }
    public var totalVAT: Money { Money(amountMinor: totalVATMinor, currency: currency) }
    public var totalNet: Money { Money(amountMinor: totalNetMinor, currency: currency) }
    public var totalIncome: Money { Money(amountMinor: totalIncomeMinor, currency: currency) }
    /// Net position = income − gross expenses (a quick "did I profit" line).
    public var netPosition: Money { Money(amountMinor: totalIncomeMinor - totalGrossMinor, currency: currency) }
    public var isEmpty: Bool { lines.isEmpty }
}

/// Builds + renders expense reports. Pure / stateless.
public struct ExpenseReportBuilder: Sendable {

    private let vat = VATCalculator()

    public init() {}

    /// Build an `ExpenseReport` for `currency` from business-scoped transactions + a mileage log.
    ///
    /// - Expense lines: business DEBITs in `currency`, in `dateRange`, VAT extracted at `vatRate`.
    /// - Travel lines: `MileageEntry`s in `currency`, in `dateRange` (no VAT applied).
    /// - Income total: business CREDITs in `currency`, in `dateRange`.
    /// Lines are sorted oldest → newest with a stable id tie-break.
    public func build(
        currency: Currency,
        transactions: [Transaction],
        mileage: [MileageEntry] = [],
        vatRate: VATRate = .omanStandard,
        in dateRange: ClosedRange<Date>? = nil,
        categoryName: @Sendable (UUID?) -> String? = { _ in nil }
    ) -> ExpenseReport {
        func inRange(_ d: Date) -> Bool { dateRange.map { $0.contains(d) } ?? true }

        var lines: [ExpenseReport.Line] = []
        // PERF-188/PERF-313: pre-size the line accumulator for the worst case (every debit + every mileage
        // entry becomes a line) so appends don't reallocate; the array is then sorted exactly once below.
        lines.reserveCapacity(transactions.count + mileage.count)
        var totalGross: Int64 = 0, totalIncome: Int64 = 0   // RPT-34: totalNet/totalVAT derived at the end
        // RPT-34: accumulate the VAT-bearing gross separately so the RETURN total VAT is computed ONCE from
        // the summed gross (`vat(Σgross)`) rather than as the sum of independently-rounded per-line VATs
        // (`Σvat(gross)`), which drift apart by up to N baisa. Per-line VAT is still shown for detail.
        var vatBearingGross: Int64 = 0

        // FIN-01: a declined attempt moved no money — it must never appear as a business expense.
        for tx in transactions where tx.isBusiness && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) && inRange(tx.date) {
            switch tx.direction {
            case .debit:
                let breakdown = vat.extractingVAT(fromGross: tx.amount, rate: vatRate)
                lines.append(ExpenseReport.Line(
                    id: tx.id,
                    date: tx.date,
                    payee: tx.merchantName ?? "",
                    categoryName: categoryName(tx.categoryId),
                    grossMinor: tx.amount.amountMinor,
                    vatMinor: breakdown.vat.amountMinor,
                    netMinor: breakdown.net.amountMinor,
                    isTravel: false
                ))
                totalGross += tx.amount.amountMinor
                vatBearingGross += tx.amount.amountMinor
            case .credit:
                totalIncome += tx.amount.amountMinor
            case .transfer:
                break   // internal moves are neither expense nor income
            }
        }

        for entry in mileage where entry.currencyCode == currency.code && inRange(entry.date) {
            lines.append(ExpenseReport.Line(
                id: entry.id,
                date: entry.date,
                payee: entry.purpose ?? "",
                categoryName: nil,
                grossMinor: entry.amountMinor,
                vatMinor: 0,
                netMinor: entry.amountMinor,
                isTravel: true
            ))
            totalGross += entry.amountMinor
            // Mileage carries no VAT, so its net == gross; it's folded into totalNet via the RPT-34
            // recompute below (totalNet = totalGross − totalVAT), keeping every total internally consistent.
        }

        lines.sort { $0.date != $1.date ? $0.date < $1.date : $0.id.uuidString < $1.id.uuidString }

        // RPT-34: derive the return's VAT once from the summed VAT-bearing gross (mileage excluded), and
        // net as gross − VAT, so `totalVAT` and `totalNet` are consistent with `totalGross` (Σ = f(Σ)).
        let totalVAT = vat.extractingVAT(
            fromGross: Money(amountMinor: vatBearingGross, currency: currency), rate: vatRate
        ).vat.amountMinor
        let totalNet = totalGross - totalVAT

        return ExpenseReport(
            currency: currency,
            dateRange: dateRange,
            lines: lines,
            totalGrossMinor: totalGross,
            totalVATMinor: totalVAT,
            totalNetMinor: totalNet,
            totalIncomeMinor: totalIncome
        )
    }

    // MARK: - CSV (always available, offline)

    /// RFC-4180 CSV columns for the expense report.
    public static let csvColumns = ["date", "type", "payee", "category", "net", "vat", "gross", "currency"]

    /// Render the report as CSV. ISO-8601 dates (via `SyncDate` for cross-tool stability), canonical
    /// machine money values (`Money.decimalString`, ASCII, no locale) so a spreadsheet imports them
    /// numerically. Mirrors the field-escaping convention used by `LocalDataExportService`.
    public func csv(_ report: ExpenseReport) -> String {
        func money(_ minor: Int64) -> String { Money(amountMinor: minor, currency: report.currency).decimalString }

        var out = Self.csvColumns.joined(separator: ",") + "\n"
        for line in report.lines {
            out += [
                csvField(SyncDate.string(line.date)),
                csvField(line.isTravel ? "travel" : "expense"),
                csvField(line.payee),
                csvField(line.categoryName ?? ""),
                csvField(money(line.netMinor)),
                csvField(money(line.vatMinor)),
                csvField(money(line.grossMinor)),
                csvField(report.currency.code)
            ].joined(separator: ",") + "\n"
        }
        // Totals footer row.
        out += [
            csvField("TOTAL"), csvField(""), csvField(""), csvField(""),
            csvField(money(report.totalNetMinor)),
            csvField(money(report.totalVATMinor)),
            csvField(money(report.totalGrossMinor)),
            csvField(report.currency.code)
        ].joined(separator: ",") + "\n"
        return out
    }

    /// Minimal RFC-4180 escaping (mirrors `LocalDataExportService.csv`).
    private func csvField(_ field: String) -> String {
        let escaped = field
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        if escaped.contains(",") || escaped.contains("\"") {
            return "\"" + escaped.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return escaped
    }

    // MARK: - PDF content (reuses the existing branded statement renderer)

    /// Build `StatementContent` for the existing `MonthlyStatementPDFRenderer` so the expense report prints
    /// as the same flat, deep-Omani-green document — no new renderer, no new capability. All strings are
    /// pre-localized by the caller (the renderer is UI-string-free); money is formatted with `locale`.
    public func statementContent(
        _ report: ExpenseReport,
        title: String,
        subtitle: String,
        netLabel: String,
        vatLabel: String,
        grossLabel: String,
        incomeLabel: String,
        netPositionLabel: String,
        linesTitle: String,
        footer: String,
        locale: Locale = .current
    ) -> StatementContent {
        func display(_ minor: Int64) -> String {
            Money(amountMinor: minor, currency: report.currency).displayString(locale: locale, showCode: true)
        }
        let summary: [StatementContent.Row] = [
            .init(label: netLabel, amount: display(report.totalNetMinor)),
            .init(label: vatLabel, amount: display(report.totalVATMinor)),
            .init(label: grossLabel, amount: display(report.totalGrossMinor)),
            .init(label: incomeLabel, amount: display(report.totalIncomeMinor)),
            .init(label: netPositionLabel, amount: display(report.totalIncomeMinor - report.totalGrossMinor))
        ]
        let rows: [StatementContent.Row] = report.lines.map { line in
            .init(
                label: line.payee.isEmpty ? (line.categoryName ?? "—") : line.payee,
                amount: display(line.grossMinor),
                detail: line.categoryName
            )
        }
        return StatementContent(
            title: title,
            subtitle: subtitle,
            summary: summary,
            categoryTitle: linesTitle,
            categories: rows,
            footer: footer
        )
    }
}

// MARK: - NF-086 — Business-expense category report (on-screen analytics, Premium business tier)
//
// The flat `ExpenseReport`/CSV above is an EXPORT. NF-086 asks for an on-screen, business-only report
// broken down BY CATEGORY with: VAT-per-category, a deductible (reclaimable input-VAT) total, and a
// personal-vs-business split so a freelancer can see, at a glance, how much of their spend is a business
// cost and how much VAT they can reclaim. This is net-new analytics — deterministic, offline, integer
// minor units, single currency (no implicit FX), pure/stateless so the numbers test in isolation. The
// Premium business-tier gate is applied by the caller (the view), not baked into the maths.
//
// Deductibility respects per-transaction VAT treatment (NF-098): only `inputVATIsRecoverable` debits add
// to the reclaimable VAT total, and the gross of non-deductible rows is reported separately so the user
// can see what is a real business cost but NOT VAT-reclaimable. `treatment` defaults to `.standard`, so
// without NF-098 wiring everything is treated as fully reclaimable — i.e. today's behaviour.

/// One category's slice of the business-expense report. All money is integer minor units in the report's
/// single currency. `deductibleVATMinor` is the reclaimable input VAT (excludes exempt / reverse-charge);
/// `nonDeductibleGrossMinor` is the gross of expense lines whose input VAT is NOT reclaimable.
public struct ExpenseCategoryBreakdown: Hashable, Sendable, Identifiable {
    /// Stable identity = the category name (or the sentinel for "uncategorised").
    public var id: String { categoryName }
    /// Display name; the uncategorised bucket uses `ExpenseCategoryBreakdown.uncategorisedKey`.
    public let categoryName: String
    public let grossMinor: Int64
    public let vatMinor: Int64
    public let netMinor: Int64
    /// Reclaimable input VAT for this category (≤ `vatMinor`).
    public let deductibleVATMinor: Int64
    /// Gross of expense lines in this category whose input VAT is not reclaimable (exempt / reverse-charge).
    public let nonDeductibleGrossMinor: Int64
    /// Number of expense lines (transactions + travel) in this category.
    public let lineCount: Int

    /// Localization sentinel for the "no category" bucket (missing key renders the key — no compile break).
    public static let uncategorisedKey = String(localized: "report.category.uncategorised")
    /// Localization sentinel for the mileage/per-diem (travel) bucket. Mileage carries no category and no
    /// VAT, but is folded into the breakdown as its own row so `Σ categories.gross` reconciles to the
    /// report's `totalGrossMinor` (RPT-35).
    public static let travelKey = String(localized: "report.category.travel")

    public init(categoryName: String, grossMinor: Int64, vatMinor: Int64, netMinor: Int64, deductibleVATMinor: Int64, nonDeductibleGrossMinor: Int64, lineCount: Int) {
        self.categoryName = categoryName
        self.grossMinor = grossMinor
        self.vatMinor = vatMinor
        self.netMinor = netMinor
        self.deductibleVATMinor = deductibleVATMinor
        self.nonDeductibleGrossMinor = nonDeductibleGrossMinor
        self.lineCount = lineCount
    }
}

public extension ExpenseCategoryBreakdown {
    func gross(in currency: Currency) -> Money { Money(amountMinor: grossMinor, currency: currency) }
    func vat(in currency: Currency) -> Money { Money(amountMinor: vatMinor, currency: currency) }
    func net(in currency: Currency) -> Money { Money(amountMinor: netMinor, currency: currency) }
    func deductibleVAT(in currency: Currency) -> Money { Money(amountMinor: deductibleVATMinor, currency: currency) }
}

/// Personal-vs-business spend split for one currency over the same window. Lets a freelancer see how much
/// of total spend is a business cost. Built over ALL (business + personal) debits — NOT just the business
/// subset the expense report uses — so the proportion is meaningful. Income/credits are excluded (this is a
/// SPEND split). `excludedFromReports` rows are skipped, matching the rest of the reporting pipeline.
public struct BusinessPersonalSplit: Hashable, Sendable {
    public let currency: Currency
    public let businessSpendMinor: Int64
    public let personalSpendMinor: Int64
    public let businessCount: Int
    public let personalCount: Int

    public init(currency: Currency, businessSpendMinor: Int64, personalSpendMinor: Int64, businessCount: Int, personalCount: Int) {
        self.currency = currency
        self.businessSpendMinor = businessSpendMinor
        self.personalSpendMinor = personalSpendMinor
        self.businessCount = businessCount
        self.personalCount = personalCount
    }

    public var businessSpend: Money { Money(amountMinor: businessSpendMinor, currency: currency) }
    public var personalSpend: Money { Money(amountMinor: personalSpendMinor, currency: currency) }
    public var totalSpendMinor: Int64 { businessSpendMinor + personalSpendMinor }
    public var totalSpend: Money { Money(amountMinor: totalSpendMinor, currency: currency) }
    public var isEmpty: Bool { businessCount == 0 && personalCount == 0 }

    /// Business share of total spend, 0…1. Returns 0 when there is no spend (avoids divide-by-zero).
    public var businessFraction: Double {
        let total = totalSpendMinor
        return total == 0 ? 0 : Double(businessSpendMinor) / Double(total)
    }
    /// Business share as a whole percent (0…100), rounded — for a compact on-screen label.
    public var businessPercent: Int { Int((businessFraction * 100).rounded()) }
}

/// The complete on-screen business-expense report model (NF-086): the underlying flat `ExpenseReport`, the
/// per-category breakdown (sorted largest-gross first), the reclaimable-VAT total, and the personal-vs-
/// business split. A view binds directly to this; it carries no UI, so it tests in isolation.
public struct BusinessExpenseAnalytics: Hashable, Sendable {
    public let report: ExpenseReport
    /// Per-category slices, sorted by gross descending (largest cost first), name as a stable tie-break.
    public let categories: [ExpenseCategoryBreakdown]
    /// Total reclaimable input VAT across all categories (the "deductible" headline figure).
    public let totalDeductibleVATMinor: Int64
    /// Personal-vs-business spend split over the same window/currency.
    public let split: BusinessPersonalSplit

    public init(report: ExpenseReport, categories: [ExpenseCategoryBreakdown], totalDeductibleVATMinor: Int64, split: BusinessPersonalSplit) {
        self.report = report
        self.categories = categories
        self.totalDeductibleVATMinor = totalDeductibleVATMinor
        self.split = split
    }

    public var currency: Currency { report.currency }
    public var totalDeductibleVAT: Money { Money(amountMinor: totalDeductibleVATMinor, currency: report.currency) }
    public var isEmpty: Bool { report.isEmpty && split.isEmpty }
    /// Largest-spend category (already sorted), if any — for a "top cost" highlight.
    public var topCategory: ExpenseCategoryBreakdown? { categories.first }
}

public extension ExpenseReportBuilder {

    /// Build the full on-screen business-expense analytics (NF-086): a category breakdown with VAT and
    /// deductible totals per category, plus the personal-vs-business spend split.
    ///
    /// - `transactions`: pass the FULL set (business + personal). The expense report + category breakdown
    ///   consider only business rows; the split needs personal rows too, so they are passed once here.
    /// - `treatment`: per-transaction VAT treatment (NF-098). Default `.standard` ⇒ all input VAT
    ///   reclaimable (today's behaviour). Drives `deductibleVATMinor` and the deductible headline.
    ///
    /// Deterministic, offline, single currency. The Premium business-tier gate belongs to the caller.
    func analytics(
        currency: Currency,
        transactions: [Transaction],
        mileage: [MileageEntry] = [],
        vatRate: VATRate = .omanStandard,
        in dateRange: ClosedRange<Date>? = nil,
        treatment: @Sendable (Transaction) -> VATTreatment = { _ in .standard },
        categoryName: @Sendable (UUID?) -> String? = { _ in nil }
    ) -> BusinessExpenseAnalytics {
        let report = build(
            currency: currency,
            transactions: transactions,
            mileage: mileage,
            vatRate: vatRate,
            in: dateRange,
            categoryName: categoryName
        )
        let breakdown = categoryBreakdown(
            currency: currency,
            transactions: transactions,
            mileage: mileage,
            vatRate: vatRate,
            in: dateRange,
            treatment: treatment,
            categoryName: categoryName
        )
        let split = personalVsBusinessSplit(currency: currency, transactions: transactions, in: dateRange)
        let totalDeductible = breakdown.reduce(Int64(0)) { $0 + $1.deductibleVATMinor }
        return BusinessExpenseAnalytics(
            report: report,
            categories: breakdown,
            totalDeductibleVATMinor: totalDeductible,
            split: split
        )
    }

    /// Per-category breakdown of business EXPENSES for one currency (NF-086). Each business debit's gross is
    /// split into net + VAT (treating the bank amount as VAT-inclusive, the Oman case); the VAT is added to
    /// the category's deductible total only when its treatment leaves input VAT reclaimable. Mileage/per-diem
    /// (matching the same currency + range as `build`) is folded into its own `travelKey` bucket — carrying no
    /// VAT (net == gross, deductible 0) — so `Σ categories.gross` reconciles to the report's `totalGrossMinor`
    /// (RPT-35). Sorted by gross descending, then name, for a stable largest-cost-first layout. Uncategorised
    /// rows fold into the `uncategorisedKey` bucket.
    func categoryBreakdown(
        currency: Currency,
        transactions: [Transaction],
        mileage: [MileageEntry] = [],
        vatRate: VATRate = .omanStandard,
        in dateRange: ClosedRange<Date>? = nil,
        treatment: @Sendable (Transaction) -> VATTreatment = { _ in .standard },
        categoryName: @Sendable (UUID?) -> String? = { _ in nil }
    ) -> [ExpenseCategoryBreakdown] {
        func inRange(_ d: Date) -> Bool { dateRange.map { $0.contains(d) } ?? true }

        // Accumulator per category, keyed by display name.
        struct Acc { var gross: Int64 = 0; var vat: Int64 = 0; var net: Int64 = 0; var deductible: Int64 = 0; var nonDeductibleGross: Int64 = 0; var count: Int = 0 }
        var buckets: [String: Acc] = [:]

        for tx in transactions
        where tx.direction == .debit && tx.isBusiness && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) && inRange(tx.date) {
            let key = categoryName(tx.categoryId) ?? ExpenseCategoryBreakdown.uncategorisedKey
            let t = treatment(tx)
            let breakdown = vat.extractingVAT(fromGross: tx.amount, rate: t.effectiveRate(standard: vatRate))
            var acc = buckets[key] ?? Acc()
            acc.gross += breakdown.gross.amountMinor
            acc.vat += breakdown.vat.amountMinor
            acc.net += breakdown.net.amountMinor
            if t.inputVATIsRecoverable {
                acc.deductible += breakdown.vat.amountMinor
            } else {
                acc.nonDeductibleGross += breakdown.gross.amountMinor
            }
            acc.count += 1
            buckets[key] = acc
        }

        // RPT-35: fold mileage/per-diem into a dedicated travel bucket (no VAT ⇒ net == gross, deductible 0)
        // so `Σ categories.gross` reconciles to `build`'s `totalGrossMinor`, which also includes mileage.
        for entry in mileage where entry.currencyCode == currency.code && inRange(entry.date) {
            var acc = buckets[ExpenseCategoryBreakdown.travelKey] ?? Acc()
            acc.gross += entry.amountMinor
            acc.net += entry.amountMinor
            acc.count += 1
            buckets[ExpenseCategoryBreakdown.travelKey] = acc
        }

        return buckets
            .map { name, a in
                ExpenseCategoryBreakdown(
                    categoryName: name,
                    grossMinor: a.gross,
                    vatMinor: a.vat,
                    netMinor: a.net,
                    deductibleVATMinor: a.deductible,
                    nonDeductibleGrossMinor: a.nonDeductibleGross,
                    lineCount: a.count
                )
            }
            .sorted { $0.grossMinor != $1.grossMinor ? $0.grossMinor > $1.grossMinor : $0.categoryName < $1.categoryName }
    }

    /// Personal-vs-business SPEND split for one currency (NF-086). Counts DEBITs only (income is not spend),
    /// skips `excludedFromReports` rows, and partitions each by `isBusiness`. Single currency, no FX.
    func personalVsBusinessSplit(
        currency: Currency,
        transactions: [Transaction],
        in dateRange: ClosedRange<Date>? = nil
    ) -> BusinessPersonalSplit {
        func inRange(_ d: Date) -> Bool { dateRange.map { $0.contains(d) } ?? true }
        var businessMinor: Int64 = 0, personalMinor: Int64 = 0, businessCount = 0, personalCount = 0
        for tx in transactions
        where tx.direction == .debit && tx.amount.currency == currency && !tx.excludedFromReports && tx.status.affectsBalance && !ReportingService.isTransfer(tx, []) && inRange(tx.date) {
            if tx.isBusiness {
                businessMinor += tx.amount.amountMinor
                businessCount += 1
            } else {
                personalMinor += tx.amount.amountMinor
                personalCount += 1
            }
        }
        return BusinessPersonalSplit(
            currency: currency,
            businessSpendMinor: businessMinor,
            personalSpendMinor: personalMinor,
            businessCount: businessCount,
            personalCount: personalCount
        )
    }

    /// CSV of the per-category breakdown (always available, offline) — a companion to the line-level `csv`.
    /// Canonical machine money values (`Money.decimalString`, ASCII, no locale) so a spreadsheet imports
    /// them numerically. Same RFC-4180 escaping as the line export. A TOTAL footer closes the table.
    func categoryCSV(_ analytics: BusinessExpenseAnalytics) -> String {
        let currency = analytics.currency
        func money(_ minor: Int64) -> String { Money(amountMinor: minor, currency: currency).decimalString }
        let columns = ["category", "lines", "net", "vat", "deductible_vat", "non_deductible_gross", "gross", "currency"]

        var out = columns.joined(separator: ",") + "\n"
        for c in analytics.categories {
            out += [
                csvField(c.categoryName),
                csvField(String(c.lineCount)),
                csvField(money(c.netMinor)),
                csvField(money(c.vatMinor)),
                csvField(money(c.deductibleVATMinor)),
                csvField(money(c.nonDeductibleGrossMinor)),
                csvField(money(c.grossMinor)),
                csvField(currency.code)
            ].joined(separator: ",") + "\n"
        }
        let totalLines = analytics.categories.reduce(0) { $0 + $1.lineCount }
        let totalNonDeductible = analytics.categories.reduce(Int64(0)) { $0 + $1.nonDeductibleGrossMinor }
        out += [
            csvField("TOTAL"),
            csvField(String(totalLines)),
            csvField(money(analytics.report.totalNetMinor)),
            csvField(money(analytics.report.totalVATMinor)),
            csvField(money(analytics.totalDeductibleVATMinor)),
            csvField(money(totalNonDeductible)),
            csvField(money(analytics.report.totalGrossMinor)),
            csvField(currency.code)
        ].joined(separator: ",") + "\n"
        return out
    }
}
