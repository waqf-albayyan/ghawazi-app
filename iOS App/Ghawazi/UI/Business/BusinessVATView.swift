// 122 + 124 — Business / VAT hub. A single Settings destination that surfaces the deterministic
// business set: the VAT (5%) summary over BUSINESS-scoped transactions (VATCalculator, task 122),
// freelance income (FreelanceIncomeService, task 123), and a CSV expense-report export for a date range
// (ExpenseReportBuilder, task 124). All three use the same complete local read.
import SwiftUI
import UniformTypeIdentifiers

extension VATRate {
    var displayPercentage: String {
        (Double(basisPoints) / 10_000).formatted(.percent.precision(.fractionLength(0...2)))
    }
}

struct BusinessVATView: View {
    let repository: any TransactionRepository
    let categories: [Category]
    @EnvironmentObject private var env: AppEnvironment
    @Binding var defaultBusinessScopeOn: Bool
    /// S16 — editable VAT rate in BASIS POINTS (500 == 5%). Persisted on `FeatureFlags`; bound here so the
    /// Stepper writes through. Threaded into the VAT summary + CSV export.
    @Binding var vatRateBasisPoints: Int

    @StateObject private var read = LedgerReadState<[Transaction]>()
    @State private var attempt = 0
    @State private var exportRequest: Currency?
    @State private var changed = false
    // Used only by sections mounted after a completed read.
    @State private var transactions: [Transaction] = []
    /// perf-5 — per-currency derived business figures (VAT summary, freelance summary, export emptiness)
    /// baked once when the inputs (transactions / VAT rate / date range) change, instead of re-running
    /// `VATCalculator`/`FreelanceIncomeService`/`ExpenseReportBuilder` inside `body` on every pass.
    @State private var derived: [String: BusinessCurrencyDerived] = [:]
    /// S16 — local mirror the Stepper drives, to avoid re-publishing the persisted store on every tick.
    /// Seeded from `vatRateBasisPoints` on appear, written through on change.
    @State private var vatRateBasisPointsLocal: Int = VATRate.omanStandard.basisPoints

    // Date range for VAT + export. Defaults to the current calendar year.
    // UI2-32 — both endpoints are anchored on the report calendar (Asia/Muscat), not a raw device
    // instant, so a transaction dated near midnight / a year boundary isn't dropped by a mismatched
    // time base between `fromDate` (start of year) and `toDate`.
    @State private var fromDate: Date = BusinessVATView.startOfYear()
    @State private var toDate: Date = BusinessVATView.endOfDay(Date())

    // CSV export plumbing (mirrors PrivacyTrustView's .fileExporter pattern).
    @State private var exportDocument: PlainDataDocument?
    @State private var showExporter = false

    private static let cal = ReportingService.reportCalendar
    private let vat = VATCalculator()
    private let freelance = FreelanceIncomeService()
    private let reportBuilder = ExpenseReportBuilder()

    private var dateRange: ClosedRange<Date> {
        // UI2-32 — anchor both endpoints on the report calendar and cover the full final day, so the
        // inclusive `.contains()` in VATCalculator/ExpenseReportBuilder doesn't clip a transaction dated
        // later on the "To" day than the picker's time-of-day instant.
        let lo = Self.cal.startOfDay(for: min(fromDate, toDate))
        let hi = Self.endOfDay(max(fromDate, toDate))
        return lo...hi
    }

    /// S16 — the live VAT rate the calculator + export use, derived from the Stepper's local mirror.
    private var vatRate: VATRate { VATRate(basisPoints: vatRateBasisPointsLocal) }

    /// The business currencies present — VAT/export are single-currency (no implicit FX).
    private var currencies: [Currency] {
        var seen = Set<String>()
        var result: [Currency] = []
        for tx in transactions where tx.isBusiness {
            if seen.insert(tx.amount.currency.code).inserted { result.append(tx.amount.currency) }
        }
        return result.isEmpty ? [.omr] : result.sorted { $0.code < $1.code }
    }

    var body: some View {
        Form {
            // FREE — personal/business default (121).
            Section {
                Toggle(String(localized: "Default new transactions to business"),
                       isOn: $defaultBusinessScopeOn)
                // S16 — editable VAT rate. Stored in basis points; stepped in 0.5% (50 bp) increments,
                // clamped 0…100%. Stepper drives the local mirror; we write through on change.
                Stepper(value: $vatRateBasisPointsLocal, in: 0...10_000, step: 50) {
                    PlanningValueRow {
                        Text("VAT rate")
                    } value: {
                        Text(vatRate.displayPercentage).monospacedDigit()
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
                .accessibilityLabel(Text("VAT rate"))
                .accessibilityValue(vatRate.displayPercentage)
            } footer: {
                Text("Tag a transaction as business on its detail screen, or default new ones here.")
            }

            if read.phase == .loading {
                Section { ProgressView() }
            } else if read.current == nil {
                Section { LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 } }
            } else {
                if changed {
                    Section { Text(String(localized: "ledger.read.changed", defaultValue: "The data changed. Review the updated figures before exporting.")) }
                }
                dateSection
                ForEach(currencies, id: \.code) { currency in
                    vatSection(for: currency)
                    // FEAT-157 — Oman quarterly VAT filing (5-box) return for this currency. Standard-rate
                    // only for now (see VATFilingReportView note).
                    Section {
                        NavigationLink {
                            VATFilingReportView(transactions: transactions, currency: currency, rate: vatRate)
                        } label: {
                            PlanningValueRow(icon: MuscatIcon(systemName: "doc.text.magnifyingglass", tone: .iris)) {
                                Text("Quarterly VAT filing").font(ThemeTokens.fontBodyMedium)
                            } value: {
                                Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                            }
                        }
                    }
                    freelanceSection(for: currency)
                    exportSection(for: currency)
                }
            }
        }
        .navigationTitle(String(localized: "Business & VAT"))
        .task(id: attempt) { _ = await reload() }
        .task(id: exportRequest) {
            guard let currency = exportRequest else { return }
            await exportCSV(currency: currency)
            exportRequest = nil
        }
        .onAppear { vatRateBasisPointsLocal = vatRateBasisPoints }   // S16 — seed Stepper from persisted store
        .onChange(of: vatRateBasisPointsLocal) { _, newValue in
            vatRateBasisPoints = newValue                            // S16 — write the edit through to UserDefaults
            recomputeDerived()                                       // perf-5 — rate change reshapes the figures
        }
        .onChange(of: fromDate) { _, _ in recomputeDerived() }
        .onChange(of: toDate) { _, _ in recomputeDerived() }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: "ghawazi-expense-report"
        ) { _ in
            exportDocument = nil
        }
    }

    private var dateSection: some View {
        Section {
            DatePicker("From", selection: $fromDate, in: ...toDate, displayedComponents: .date)
                .environment(\.timeZone, Self.cal.timeZone)
            // UI2-31 — constrain "To" to on/after "From" so the picker can't produce an inverted range
            // that `dateRange` would silently swap, leaving labels and computed VAT period out of sync.
            DatePicker("To", selection: $toDate, in: fromDate..., displayedComponents: .date)
                .environment(\.timeZone, Self.cal.timeZone)
        }
    }

    @ViewBuilder
    private func vatSection(for currency: Currency) -> some View {
        // perf-5 — read the baked VAT summary instead of re-running the calculator per body pass.
        let s = derived[currency.code]?.vat
            ?? vat.summary(currency: currency, transactions: transactions, rate: vatRate, in: dateRange)
        Section(header: Text("VAT summary — \(currency.code)")) {
            if s.isEmpty {
                Text("No business transactions in this range.")
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                moneyRow(String(localized: "Output VAT (sales)"), s.outputVAT)
                moneyRow(String(localized: "Input VAT (purchases)"), s.inputVAT)
                moneyRow(String(localized: "Net VAT payable"), s.netVAT, icon: MuscatIcon(systemName: "doc.text", tone: .honey))
            }
        }
    }

    @ViewBuilder
    private func freelanceSection(for currency: Currency) -> some View {
        // perf-5 — read the baked freelance summary instead of re-running the service per body pass.
        let f = derived[currency.code]?.freelance
            ?? freelance.summary(currency: currency, transactions: transactions, in: dateRange)
        if !f.isEmpty {
            Section(String(localized: "Freelance income")) {
                moneyRow(String(localized: "Freelance income"), f.total, icon: MuscatIcon(systemName: "briefcase", tone: .sky))
                ForEach(f.byClient.prefix(5)) { client in
                    moneyRow(client.client ?? "—", client.total)
                }
            }
        }
    }

    @ViewBuilder
    private func exportSection(for currency: Currency) -> some View {
        // perf-5 — read the baked emptiness flag instead of building the whole report per body pass just
        // to check `.isEmpty` (the full report is still rebuilt on tap, in `exportCSV`).
        let reportIsEmpty = derived[currency.code]?.reportIsEmpty
            ?? reportBuilder.build(currency: currency, transactions: transactions,
                                   vatRate: vatRate, in: dateRange, categoryName: { _ in nil }).isEmpty
        Section(String(localized: "Export expense report")) {
            Button(String(localized: "Export as CSV")) { exportRequest = currency }
                .disabled(reportIsEmpty)
        }
    }

    private func moneyRow(_ label: String, _ money: Money, icon: MuscatIcon? = nil) -> some View {
        let emphasize = icon != nil
        return PlanningValueRow(icon: icon) {
            Text(label).font(emphasize ? ThemeTokens.fontBodyMedium : ThemeTokens.fontBody)
                .lineLimit(nil)
        } value: {
            // ACC-08 + UX#12: locale digits + LTR-pinned amount.
            CurrencyAmount(money, symbolHeight: 15)
                .font(emphasize ? ThemeTokens.fontTitle3.weight(.semibold) : ThemeTokens.fontBodyMedium)
                .foregroundStyle(emphasize ? ThemeTokens.textPrimary : ThemeTokens.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func reload() async -> Bool {
        showExporter = false
        exportDocument = nil
        changed = false
        guard let fresh = await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty, read: {
            try await repository.fetchAll()
        }) else { return false }
        transactions = fresh
        recomputeDerived()
        return true
    }

    private func exportCSV(currency: Currency) async {
        guard let displayed = read.current else { return }
        let range = dateRange
        let rate = vatRate
        guard await reload(), !Task.isCancelled, let fresh = read.current else { return }
        guard fresh == displayed, range == dateRange, rate == vatRate else {
            changed = true
            return
        }
        let report = reportBuilder.build(
            currency: currency, transactions: transactions, vatRate: vatRate, in: dateRange,
            categoryName: { [categories] id in
                guard let id else { return nil }
                return categories.first(where: { $0.id == id })?.localizedName()
            })
        guard !report.isEmpty else { return }
        let csv = reportBuilder.csv(report)
        exportDocument = PlainDataDocument(data: Data(csv.utf8))
        showExporter = true
    }

    private static func startOfYear() -> Date {
        let now = Date()
        let comps = cal.dateComponents([.year], from: now)
        return cal.date(from: comps) ?? now
    }

    /// UI2-32 — last representable instant of `date`'s day in the report calendar (Asia/Muscat), so an
    /// inclusive range's upper bound spans the whole day rather than an early-in-the-day instant.
    private static func endOfDay(_ date: Date) -> Date {
        guard let next = cal.dateInterval(of: .day, for: date)?.end else { return date }
        return Date(timeIntervalSinceReferenceDate: next.timeIntervalSinceReferenceDate.nextDown)
    }

    /// perf-5 — rebuild the per-currency derived figures once, keyed on the current inputs. Called on
    /// load and whenever the VAT rate or the date range changes, so `body` only reads precomputed values.
    private func recomputeDerived() {
        guard read.current != nil else { return }
        let range = dateRange
        let rate = vatRate
        var next: [String: BusinessCurrencyDerived] = [:]
        for currency in currencies {
            let vatSummary = vat.summary(currency: currency, transactions: transactions, rate: rate, in: range)
            let freelanceSummary = freelance.summary(currency: currency, transactions: transactions, in: range)
            let report = reportBuilder.build(currency: currency, transactions: transactions,
                                             vatRate: rate, in: range, categoryName: { _ in nil })
            next[currency.code] = BusinessCurrencyDerived(
                vat: vatSummary, freelance: freelanceSummary, reportIsEmpty: report.isEmpty)
        }
        derived = next
    }
}

/// perf-5 — baked per-currency business figures so the render path never re-runs the calculators.
private struct BusinessCurrencyDerived {
    let vat: VATSummary
    let freelance: FreelanceIncomeSummary
    let reportIsEmpty: Bool
}
