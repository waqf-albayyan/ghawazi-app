// Cash-flow & calendar views (FB#38/#39/#40/#42/#44): a daily net-flow calendar, an inflow/outflow
// timeline, a deterministic month-end projection, a days-of-runway indicator, and a recurring-vs-one-off
// split. Visualizes the pure outputs of `CashFlowService`; all gating + data prep happens in the host.
//
// Pure inputs (no environment reads, no fetching) so the screen previews + unit-tests its `state(...)`
// gate exactly like `AdvancedChartsView`. Flat brand styling — no gradients (brand rule). Net is
// colored with the semantic credit/debit tokens: green when money came in, red when it went out.
import SwiftUI
import Charts

/// Whether the cash-flow section renders, given the gate + data. Pure so it is unit-testable and so a
/// beginner (advanced mode off) sees nothing at all — not an empty placeholder.
enum CashFlowSectionState: Equatable {
    case hidden   // gate off → render nothing
    case empty    // gate on, but no cash flow to show
    case ready    // gate on, with data
}

/// The cash-flow analytics section shown under Reports (advanced + premium, gated by the host).
struct CashFlowView: View {
    /// Whether the section is allowed to show (advanced mode AND entitled — decided by the host).
    let enabled: Bool
    /// Contiguous per-day series (FB#39 timeline). Empty when there's no flow.
    let daily: [DailyCashFlow]
    /// The current month's calendar grid (FB#38). Every day of the month, zero on quiet days.
    let monthDays: [DailyCashFlow]
    /// Deterministic month-end projection (FB#40), or nil when unavailable.
    let projection: MonthEndProjection?
    /// Days-of-runway estimate (FB#42), or nil when no balance is known to compute it.
    let runway: RunwayEstimate?
    /// Recurring-vs-one-off split (FB#44).
    let recurring: RecurringSplit?

    // MARK: - Precomputed render data (PE-009 / PE-010)
    //
    // The body used to rebuild these every pass: `timelineChart` re-`flatMap`'d the whole `daily`
    // series into fresh `[FlowPoint]`s (two `Date.formatted` + `majorValue` calls per day), and the
    // calendar grid recomputed `peak`, leading blanks, and per-cell `Date` formatting for the full
    // month on each re-eval. We compute them ONCE here, in `init`, so SwiftUI re-evals only reuse the
    // baked arrays (same defect class as audit #51 on AdvancedCharts). All derivation is pure.

    /// PE-009: the timeline series, computed once from `daily`.
    private let timelinePoints: [FlowPoint]
    /// PE-009: localized "In" legend/scale key, computed once.
    private let inLabel: String
    /// PE-009: localized "Out" legend/scale key, computed once.
    private let outLabel: String
    /// PE-010: the month grid baked into per-cell render data, computed once from `monthDays`.
    private let calendarCells: [CalendarCellData]
    /// PE-010: number of leading blank cells before day 1, computed once.
    private let calendarLeadingBlanks: Int

    /// Explicit initializer mirroring the synthesized memberwise signature (call sites are unchanged),
    /// but it also precomputes the timeline + calendar render data so `body` never rebuilds them.
    init(
        enabled: Bool,
        daily: [DailyCashFlow],
        monthDays: [DailyCashFlow],
        projection: MonthEndProjection?,
        runway: RunwayEstimate?,
        recurring: RecurringSplit?
    ) {
        self.enabled = enabled
        self.daily = daily
        self.monthDays = monthDays
        self.projection = projection
        self.runway = runway
        self.recurring = recurring

        // PE-009 — bake the inflow/outflow bars once.
        let inLabel = String(localized: "In")
        let outLabel = String(localized: "Out")
        self.inLabel = inLabel
        self.outLabel = outLabel
        self.timelinePoints = daily.flatMap { day -> [FlowPoint] in
            let label = Self.dayLabel(day.day)
            return [
                FlowPoint(id: day.day, label: label,
                          value: Self.majorValue(day.inflow), kind: inLabel),
                FlowPoint(id: day.day.addingTimeInterval(1), label: label,
                          value: -Self.majorValue(day.outflow), kind: outLabel),
            ]
        }

        // PE-010 — bake peak, leading blanks, and per-cell number/label/fraction once.
        let peak = monthDays.map { Swift.abs($0.netMinor) }.max() ?? 0
        self.calendarLeadingBlanks = Self.leadingBlankCount(for: monthDays.first?.day)
        self.calendarCells = monthDays.map { day in
            let fraction = peak > 0 ? Double(Swift.abs(day.netMinor)) / Double(peak) : 0
            let base = day.isPositive
                ? ThemeTokens.selectedCredit
                : (day.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.separator)
            let opacity = day.isFlat ? 0.18 : (0.25 + 0.6 * fraction)
            return CalendarCellData(
                id: day.day,
                number: Self.dayNumber(day.day),
                fillColor: base,
                fillOpacity: opacity,
                accessibilityLabel: Self.dayAccessibilityLabel(day)
            )
        }
    }

    /// The done-when, as a pure function: the section appears only when enabled AND there is something
    /// to show (any daily flow, a non-zero recurring split, or a runway/projection).
    static func state(
        enabled: Bool,
        daily: [DailyCashFlow],
        recurring: RecurringSplit?,
        projection: MonthEndProjection?,
        runway: RunwayEstimate?
    ) -> CashFlowSectionState {
        guard enabled else { return .hidden }
        let hasDaily = !daily.isEmpty
        let hasRecurring = recurring.map { !$0.isEmpty } ?? false
        let hasProjection = projection != nil
        let hasRunway = runway != nil
        return (hasDaily || hasRecurring || hasProjection || hasRunway) ? .ready : .empty
    }

    private var state: CashFlowSectionState {
        Self.state(enabled: enabled, daily: daily, recurring: recurring, projection: projection, runway: runway)
    }

    var body: some View {
        switch state {
        case .hidden:
            EmptyView()
        case .empty:
            CashFlowCard(title: String(localized: "Cash flow")) {
                Text("No cash flow to show yet.")
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        case .ready:
            VStack(alignment: .leading, spacing: ThemeTokens.spaceLG) {
                Label("Cash flow", systemImage: "calendar")
                    .font(ThemeTokens.fontSubheadline.weight(.semibold))
                    .foregroundStyle(ThemeTokens.textSecondary)

                if let runway {
                    CashFlowCard(title: String(localized: "Days of runway")) { runwayView(runway) }
                }
                if let projection {
                    CashFlowCard(title: String(localized: "Month-end projection")) { projectionView(projection) }
                }
                if !monthDays.isEmpty {
                    CashFlowCard(title: String(localized: "Net-flow calendar")) { calendarGrid() }
                }
                if !daily.isEmpty {
                    CashFlowCard(title: String(localized: "Cash-flow timeline")) { timelineChart() }
                }
                if let recurring, !recurring.isEmpty {
                    CashFlowCard(title: String(localized: "Recurring vs one-off")) { recurringView(recurring) }
                }
            }
        }
    }

    // MARK: - FB#42 Runway

    @ViewBuilder
    private func runwayView(_ runway: RunwayEstimate) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            if runway.isDepleted {
                Text("No balance left.")
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.selectedDebit)
            } else if let days = runway.days {
                HStack(alignment: .firstTextBaseline, spacing: ThemeTokens.spaceXS) {
                    Text("\(days)")
                        .font(ThemeTokens.fontLargeTitle)
                        .foregroundStyle(runwayColor(days))
                        .monospacedDigit()
                    Text("days left")
                        .font(ThemeTokens.fontBody)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(days) days of runway left"))
                Text("At your recent spending, your balance lasts about this long.")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                Text("You're spending less than you receive — no countdown.")
                    .font(ThemeTokens.fontCallout)
                    .foregroundStyle(ThemeTokens.selectedCredit)
            }
            HStack {
                Text("Daily spending").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                Spacer()
                CurrencyAmount(runway.averageDailyBurn, symbolHeight: 11)
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }

    /// Calm urgency cue without alarm: warning tint under a week, otherwise neutral. Stays flat.
    private func runwayColor(_ days: Int) -> Color {
        days <= 7 ? ThemeTokens.warningText : ThemeTokens.textPrimary
    }

    // MARK: - FB#40 Projection

    @ViewBuilder
    private func projectionView(_ p: MonthEndProjection) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            figureRow(title: String(localized: "So far this month"), money: p.actualNet)
            Divider()
            figureRow(title: String(localized: "Projected month-end"), money: p.projectedNet, emphasize: true)
            if !p.isComplete {
                Text("Estimated by continuing your current pace.")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }

    private func figureRow(title: String, money: Money, emphasize: Bool = false) -> some View {
        HStack {
            Text(title)
                .font(ThemeTokens.fontCallout)
                .foregroundStyle(ThemeTokens.textSecondary)
            Spacer()
            CurrencyAmount(money, prefix: money.amountMinor > 0 ? "+" : "", symbolHeight: emphasize ? 15 : 12)
                .font(emphasize ? ThemeTokens.fontTitle3 : ThemeTokens.fontBodyMedium)
                .foregroundStyle(netColor(money.amountMinor))
                .monospacedDigit()
        }
    }

    // MARK: - FB#38 Net-flow calendar

    /// A 7-column month grid; each day is a small square tinted by its net (green in / red out), with a
    /// proportional opacity so the heaviest days read strongest. Calm, flat, no gradients.
    /// PE-010: consumes `calendarCells` / `calendarLeadingBlanks` baked once in `init` — no per-body
    /// `peak` scan, leading-blank math, or per-cell `Date` formatting.
    private func calendarGrid() -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: ThemeTokens.spaceXS), count: 7)
        return VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            LazyVGrid(columns: columns, spacing: ThemeTokens.spaceXS) {
                ForEach(Array(0..<calendarLeadingBlanks), id: \.self) { _ in Color.clear.frame(height: 28) }
                ForEach(calendarCells) { cell in
                    dayCell(cell)
                }
            }
            calendarLegend
        }
    }

    private func dayCell(_ cell: CalendarCellData) -> some View {
        RoundedRectangle(cornerRadius: ThemeTokens.cornerSM, style: .continuous)
            .fill(cell.fillColor.opacity(cell.fillOpacity))
            .frame(height: 28)
            .overlay(
                Text("\(cell.number)")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textPrimary)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(cell.accessibilityLabel))
    }

    private var calendarLegend: some View {
        HStack(spacing: ThemeTokens.spaceMD) {
            legendSwatch(color: ThemeTokens.selectedCredit, label: String(localized: "Money in"))
            legendSwatch(color: ThemeTokens.selectedDebit, label: String(localized: "Money out"))
        }
    }

    private func legendSwatch(color: Color, label: String) -> some View {
        HStack(spacing: ThemeTokens.spaceXS) {
            RoundedRectangle(cornerRadius: 3).fill(color.opacity(0.7)).frame(width: 12, height: 12)
                .accessibilityHidden(true)
            Text(label).font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    // MARK: - FB#39 Timeline

    private struct FlowPoint: Identifiable {
        let id: Date
        let label: String
        let value: Double
        let kind: String   // localized "In" / "Out"
    }

    /// PE-010: one calendar cell's render data, baked once in `init` (number/label/fraction frozen) so
    /// the grid never re-runs `Date.formatted` or the peak scan per body pass.
    private struct CalendarCellData: Identifiable {
        let id: Date
        let number: Int
        let fillColor: Color
        let fillOpacity: Double
        let accessibilityLabel: String
    }

    /// Inflow vs outflow per day as bars over time. Money in plotted positive (green), money out
    /// plotted negative (red) so the timeline reads as a flow above/below the zero line. Flat fills.
    /// PE-009: consumes `timelinePoints` baked once in `init` — no per-body `flatMap`/format pass.
    private func timelineChart() -> some View {
        Chart(timelinePoints) { point in
            BarMark(
                x: .value("Day", point.label),
                y: .value("Amount", point.value)
            )
            .position(by: .value("Kind", point.kind))
            .foregroundStyle(point.kind == inLabel ? ThemeTokens.selectedCredit : ThemeTokens.selectedDebit)
        }
        .chartForegroundStyleScale([
            inLabel: ThemeTokens.selectedCredit,
            outLabel: ThemeTokens.selectedDebit,
        ])
        .frame(height: 200)
        // A-1 (audit 2026-08-05): this chart carried no accessibility modifiers, so VoiceOver fell back
        // to Swift Charts' per-mark defaults — bare `Double`s with no currency and no OMR 3-decimal
        // handling, and no way to learn what the chart is without stepping through every bar. The
        // heatmap directly above (`:262`) already had per-cell labels; the timeline was the gap.
        // Children are kept so per-bar navigation still works.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Money in and out per day",
                                   comment: "VoiceOver label for the cash-flow timeline chart"))
        .accessibilityValue(timelineSummary())
    }

    /// A-1 — spoken headline for `timelineChart`: how many days are plotted and the totals in each
    /// direction.
    ///
    /// Sums the source `[DailyCashFlow]` as `Money` rather than the plotted `Double`s, so the currency
    /// and OMR's three baisa digits survive into speech — precisely what the default per-mark elements
    /// lose. Overflow saturates to the running total rather than throwing: a spoken summary must never
    /// be the thing that breaks a screen.
    private func timelineSummary() -> String {
        guard let first = daily.first else {
            return String(localized: "No money movement in this period.",
                          comment: "Spoken summary for an empty cash-flow timeline")
        }
        let totalIn = daily.dropFirst().reduce(first.inflow) { acc, d in (try? acc.adding(d.inflow)) ?? acc }
        let totalOut = daily.dropFirst().reduce(first.outflow) { acc, d in (try? acc.adding(d.outflow)) ?? acc }
        return String(
            localized: "\(daily.count) days. In: \(totalIn.displayString()). Out: \(totalOut.displayString()).",
            comment: "Spoken VoiceOver summary of the cash-flow timeline: day count and totals each way"
        )
    }

    // MARK: - FB#44 Recurring vs one-off

    @ViewBuilder
    private func recurringView(_ split: RecurringSplit) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            splitRow(label: String(localized: "Recurring"), amount: split.recurringTotal, count: split.recurringCount, color: ThemeTokens.brand)
            ProgressView(value: split.recurringFraction)
                .tint(ThemeTokens.brand)
                .accessibilityLabel(Text("Recurring share"))
            splitRow(label: String(localized: "One-off"), amount: split.oneOffTotal, count: split.oneOffCount, color: ThemeTokens.textSecondary)

            if !split.recurringMerchants.isEmpty {
                Divider().padding(.vertical, ThemeTokens.spaceXS)
                ForEach(split.recurringMerchants.prefix(5)) { merchant in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(merchant.name).font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.textPrimary).lineLimit(1)
                            Text("\(merchant.monthsSeen) months").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                        }
                        Spacer()
                        CurrencyAmount(merchant.total, symbolHeight: 11)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                            .monospacedDigit()
                    }
                }
            }
        }
    }

    private func splitRow(label: String, amount: Money, count: Int, color: Color) -> some View {
        HStack {
            Text(label).font(ThemeTokens.fontCallout).foregroundStyle(color)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                CurrencyAmount(amount, symbolHeight: 12)
                    .font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textPrimary).monospacedDigit()
                Text("\(count) transactions").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
            }
        }
    }

    // MARK: - Helpers

    private func netColor(_ minor: Int64) -> Color {
        minor > 0 ? ThemeTokens.selectedCredit : (minor < 0 ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
    }

    private static func majorValue(_ money: Money) -> Double {
        Double(money.amountMinor) / Double(money.currency.minorUnitsPerMajor)
    }

    private static func dayNumber(_ date: Date) -> Int {
        ReportingService.reportCalendar.component(.day, from: date)
    }

    /// Leading blank cells so day 1 sits under the correct weekday column. The report calendar starts
    /// the week on Saturday (firstWeekday = 7), matching the Gulf convention.
    private static func leadingBlankCount(for firstDay: Date?) -> Int {
        guard let firstDay else { return 0 }
        let cal = ReportingService.reportCalendar
        let weekday = cal.component(.weekday, from: firstDay)   // 1=Sun … 7=Sat
        // Columns are ordered from firstWeekday; compute the offset within that ordering.
        return (weekday - cal.firstWeekday + 7) % 7
    }

    private static func dayLabel(_ date: Date) -> String {
        var style = Date.FormatStyle.dateTime.day().month(.abbreviated)
        style = DisplayDate.style(style, preference: FeatureFlags.persistedCalendar(),
                                  timeZone: ReportingService.reportCalendar.timeZone)
        return date.formatted(style)
    }

    private static func dayAccessibilityLabel(_ day: DailyCashFlow) -> String {
        let dateStr = day.day.formatted(.dateTime.day().month())
        if day.isFlat { return dateStr }
        let amount = Money(amountMinor: Swift.abs(day.netMinor), currency: day.inflow.currency).displayString()
        let dir = day.isPositive ? String(localized: "in") : String(localized: "out")
        return "\(dateStr), \(amount) \(dir)"
    }
}

/// A calm, flat card wrapping one cash-flow section (mirrors `AdvancedChartsView`'s `ChartCard`).
private struct CashFlowCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            Text(title)
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(ThemeTokens.textPrimary)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }
}

// MARK: - Previews

private func previewDaily() -> [DailyCashFlow] {
    CashFlowService().dailyCashFlow(currency: .omr, transactions: SampleData.transactions)
}
private func previewMonth() -> [DailyCashFlow] {
    CashFlowService().monthlyCalendar(currency: .omr, transactions: SampleData.transactions)
}
private func previewProjection() -> MonthEndProjection? {
    CashFlowService().monthEndProjection(currency: .omr, transactions: SampleData.transactions)
}
private func previewRecurring() -> RecurringSplit {
    CashFlowService().recurringSplit(currency: .omr, transactions: SampleData.transactions)
}

#Preview("Cash flow — Light") {
    ScrollView {
        CashFlowView(
            enabled: true,
            daily: previewDaily(),
            monthDays: previewMonth(),
            projection: previewProjection(),
            runway: RunwayEstimate(currency: .omr, balance: Money(amountMinor: 250_000, currency: .omr),
                                   averageDailyBurnMinor: 12_000, days: 20, windowDays: 30),
            recurring: previewRecurring()
        )
        .padding(ThemeTokens.spaceMD)
    }
    .preferredColorScheme(.light)
}

#Preview("Disabled — renders nothing") {
    CashFlowView(enabled: false, daily: previewDaily(), monthDays: previewMonth(),
                 projection: previewProjection(), runway: nil, recurring: previewRecurring())
}
