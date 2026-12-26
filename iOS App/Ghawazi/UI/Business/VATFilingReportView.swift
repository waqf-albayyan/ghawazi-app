// FEAT-157 — Oman quarterly VAT filing (5-box) return. Year picker → four quarter rows → a detail
// showing the statutory 5 boxes + a CSV export. Reuses VATCalculator's filing logic (VATFilingPeriod /
// VATReturn).
//
// STANDARD-RATE ONLY (v1): `makeReturn` accepts a per-transaction `treatment` resolver, but `Transaction`
// has no `vatTreatment` field yet, so every business transaction is treated as `.standard`. Exempt /
// zero-rated / reverse-charge handling needs a `Transaction.vatTreatment` field + a detail-screen picker
// (a separate, higher-risk change) — until then this is presented as a standard-rate working draft, not a
// signed-off filing. Single currency (no implicit FX), integer-minor throughout.
import SwiftUI
import UniformTypeIdentifiers

struct VATFilingReportView: View {
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[Transaction]>()
    @State private var checking = false
    @State private var changed = false
    @State private var failed = false
    let transactions: [Transaction]
    let currency: Currency
    var rate: VATRate = .omanStandard

    @State private var year: Int = ReportingService.reportCalendar.component(.year, from: Date())
    @State private var exportDocument: PlainDataDocument?
    @State private var showExporter = false
    @State private var exportName = "ghawazi-vat-return"

    private let vat = VATCalculator()

    /// The years to offer: the current year and the four prior (covers late/amended filings).
    private var selectableYears: [Int] {
        let now = ReportingService.reportCalendar.component(.year, from: Date())
        return Array((now - 4)...now).reversed()
    }

    private var reports: [VATFilingPeriodReport] {
        vat.filingPeriodReports(year: year, currency: currency, transactions: read.current ?? transactions, rate: rate,
                                timeZone: ReportingService.reportCalendar.timeZone)
    }

    var body: some View {
        Form {
            Section {
                Picker(String(localized: "Year"), selection: $year) {
                    ForEach(selectableYears, id: \.self) { y in
                        Text(y.formatted(.number.grouping(.never))).monospacedDigit().tag(y)
                    }
                }
            } footer: {
                Text(String(localized: "vat.filing.draft", defaultValue: "Working draft at \(rate.displayPercentage). Check the figures against your records before filing. Exempt and zero-rated transactions are treated as standard-rated."))
            }

            Section {
                ForEach(reports, id: \.period.label) { report in
                    NavigationLink {
                        returnDetail(for: report.period)
                    } label: {
                        PlanningValueRow(icon: MuscatIcon(systemName: "calendar", tone: .sky)) {
                            Text(periodTitle(report.period)).font(ThemeTokens.fontBodyMedium).lineLimit(nil)
                        } value: {
                            CurrencyAmount(report.summary.netVAT, symbolHeight: 14)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                }
            } header: {
                Text(String(localized: "Quarters"))
            } footer: {
                Text(String(localized: "The trailing figure is the net VAT for that quarter (output − reclaimable input)."))
            }
        }
        .navigationTitle(String(localized: "VAT filing \(year.formatted(.number.grouping(.never)))"))
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .commaSeparatedText,
            defaultFilename: exportName
        ) { _ in exportDocument = nil }
    }

    // Match the filing year's Gregorian picker and keep the export identifier unchanged.
    private func periodTitle(_ period: VATFilingPeriod) -> String {
        ReportsViewModel.coarseBucketLabel(period.range.lowerBound, period: .quarterly,
                                           calendar: ReportingService.reportCalendar,
                                           calendarPreference: .gregorian)
    }

    @ViewBuilder
    private func returnDetail(for period: VATFilingPeriod) -> some View {
        let ret = vat.makeReturn(for: period, currency: currency, transactions: read.current ?? transactions, standardRate: rate)
        Form {
            Section {
                box("1", String(localized: "Net sales (standard-rated)"), ret.netSales)
                box("2", String(localized: "Output VAT"), ret.outputVAT)
                box("3", String(localized: "Net purchases (reclaimable)"), ret.netPurchases)
                box("4", String(localized: "Input VAT (reclaimable)"), ret.inputVAT)
                box("5", String(localized: "Net VAT payable"), ret.netPayable, emphasize: true)
            } header: {
                Text(periodTitle(period))
            } footer: {
                Text(String(localized: "Box 5 positive means pay the tax authority; negative means a refund/credit."))
            }
            Section {
                if changed {
                    Text(String(localized: "ledger.read.changed", defaultValue: "The data changed. Review the updated figures before exporting."))
                }
                if checking {
                    ProgressView()
                } else if failed {
                    LedgerReadFailure { Task { await verify(period, displayed: ret) } }
                } else {
                    Button {
                        Task { await verify(period, displayed: ret) }
                    } label: {
                        Label(String(localized: "Export CSV"), systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle(periodTitle(period))
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { read.invalidate(); failed = false; changed = false }
    }

    private func verify(_ period: VATFilingPeriod, displayed: VATReturn) async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        changed = false
        failed = false
        exportDocument = nil
        guard let fresh = await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty, read: {
            try await env.repository.fetchAll()
        }) else { failed = true; return }
        let current = vat.makeReturn(for: period, currency: currency, transactions: fresh, standardRate: rate)
        guard current == displayed else { changed = true; return }
        exportName = "ghawazi-vat-\(period.label.replacingOccurrences(of: " ", with: "-"))"
        exportDocument = PlainDataDocument(data: Data(current.csvString.utf8))
        showExporter = true
    }

    @ViewBuilder
    private func box(_ number: String, _ title: String, _ money: Money, emphasize: Bool = false) -> some View {
        PlanningValueRow {
            HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceSM) {
                Text(number)
                    .font(ThemeTokens.fontFootnote.weight(.semibold))
                    .foregroundStyle(ThemeTokens.textSecondary)
                Text(title)
                    .font(emphasize ? ThemeTokens.fontBodyMedium : ThemeTokens.fontBody)
                    .lineLimit(nil)
                    .foregroundStyle(ThemeTokens.textPrimary)
            }
        } value: {
            CurrencyAmount(money, symbolHeight: 15)
                .font(emphasize ? ThemeTokens.fontTitle3.weight(.semibold) : ThemeTokens.fontBodyMedium)
                .foregroundStyle(emphasize ? ThemeTokens.brand : ThemeTokens.textSecondary)
        }
        .accessibilityElement(children: .combine)
    }
}
