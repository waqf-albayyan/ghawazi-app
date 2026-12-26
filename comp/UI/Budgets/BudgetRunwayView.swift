// [comp pilot] merge target: iOS App/Ghawazi/UI/Budgets/BudgetRunwayView.swift — implemented
//
// Feature #6 — Budget Runway chart (premium). Pure-presentation over a `RunwayModel` already computed
// by `BudgetRunwayService`; this view only visualizes it. Native Swift Charts, matching the flat
// deep-green brand — NO gradients, NO glow, single accent, SF Symbols only. Light AND dark are driven
// entirely by `ThemeTokens`.
//
// The premium gate is the CALLER's: the host shows this only when `env.entitlement` allows budgeting
// (parent NF-060). This view never hard-fails on entitlement — it renders whatever model it is handed.
// merge-dep: the caller premium-gates presentation (e.g. `if entitlement.isPremium { BudgetRunwayView(...) }`).
// merge-dep: app UI types — `ThemeTokens` (colors/spacing/fonts) and `CurrencyAmount` (glyph amount view,
//            in Theme/ThemeTokens.swift). Previews reference `ReportingService.reportCalendar`.
import SwiftUI
import Charts

/// A runway chart: the straight cap-paced "planned" line (dashed) vs the actual spend (solid, in the
/// debit tint), with Today and Period-end rule marks, a calm banner when pacing over, and four small
/// stat figures (Budget / Spent / Left / Over).
struct BudgetRunwayView: View {
    let model: RunwayModel

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceMD) {
            header
            if model.pace.isOverspending {
                overspendBanner
            }
            runwayChart
                .frame(height: 200)
            legend
            Divider()
            statRow
        }
        .padding(ThemeTokens.spaceMD)
        .muscatCard()
    }

    // MARK: - Header + pace status

    private var header: some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            MuscatIcon(systemName: "gauge.with.dots.needle.33percent", tone: .mint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(String(localized: "Budget runway"))
                    .font(ThemeTokens.fontTitle3)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if !model.pace.isOverspending {
                    Label(paceTitle, systemImage: paceSymbol)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(paceTint)
                }
            }
        }
    }

    /// Calm — not alarmist. A warning-tinted, low-opacity strip with a single SF Symbol and a projection
    /// caption; no red flood, no glow. Only shown when `pace == .overspending`.
    private var overspendBanner: some View {
        HStack(alignment: .top, spacing: ThemeTokens.spaceSM) {
            Image(systemName: "exclamationmark.circle")
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.semanticWarning)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Spending faster than planned"))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                projectionCaption
            }
            Spacer(minLength: 0)
        }
        .padding(ThemeTokens.spaceSM)
        .background(ThemeTokens.semanticWarning.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: ThemeTokens.cornerMD, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    /// "Projected finish OMR x.xxx" — the run-rate extrapolation, shown under the banner.
    private var projectionCaption: some View {
        PlanningValueRow {
            Text(String(localized: "Projected finish"))
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
        } value: {
            CurrencyAmount(model.projectedEnd, symbolHeight: 12)
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(model.projectedToExceedCap ? ThemeTokens.selectedDebit : ThemeTokens.textSecondary)
                .monospacedDigit()
        }
    }

    // MARK: - Chart

    /// Planned (ideal) as a dashed line, actual spend as a solid debit-tinted line, the current point as a
    /// dot, and vertical rule marks for Today and Period-end. Distinct `series:` keys keep the two lines
    /// from being joined into one path.
    private var runwayChart: some View {
        Chart {
            // Planned / ideal — the straight cap-paced line, dashed and quiet.
            ForEach(plannedPoints) { p in
                LineMark(
                    x: .value("Date", p.date),
                    y: .value("Amount", p.value),
                    series: .value("Series", plannedLabel)
                )
            }
            .foregroundStyle(ThemeTokens.textTertiary)
            .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            .interpolationMethod(.linear)

            // Actual — the solid debit line up to "you are here".
            ForEach(actualPoints) { p in
                LineMark(
                    x: .value("Date", p.date),
                    y: .value("Amount", p.value),
                    series: .value("Series", actualLabel)
                )
            }
            .foregroundStyle(ThemeTokens.selectedDebit)
            .lineStyle(StrokeStyle(lineWidth: 2))
            .interpolationMethod(.linear)

            // "You are here" marker.
            PointMark(
                x: .value("Date", model.actualPoint.date),
                y: .value("Amount", majorValue(model.actualPoint.amountMinor))
            )
            .foregroundStyle(ThemeTokens.selectedDebit)
            .symbolSize(60)

            // Today rule.
            RuleMark(x: .value("Today", model.now))
                .foregroundStyle(ThemeTokens.separator)
                .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .annotation(position: .top, alignment: .leading) {
                    ruleLabel(String(localized: "Today"))
                }

            // Period-end rule.
            RuleMark(x: .value("Period end", model.periodEnd))
                .foregroundStyle(ThemeTokens.separator)
                .lineStyle(StrokeStyle(lineWidth: 1))
                .annotation(position: .top, alignment: .trailing) {
                    ruleLabel(String(localized: "Period end"))
                }
        }
        .chartYAxis {
            AxisMarks(position: .leading)
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3))
        }
        // A-1 (audit 2026-08-05): the runway chart carried no accessibility modifiers, so VoiceOver got
        // Swift Charts' per-mark defaults — raw `Double`s for two interleaved series plus three rule
        // marks, with no way to tell planned from actual. The stat cards below already announce their
        // figures; the chart, which is the whole point of the screen, said nothing useful. `.ignore`
        // (not `.contain`) here on purpose: stepping mark-by-mark through two overlapping unlabeled
        // series is noise, and the summary carries every number the marks encode.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(String(localized: "budget.runway.a11y.label", defaultValue: "Budget runway",
                                   comment: "VoiceOver label for the budget runway chart"))
        .accessibilityValue(runwayAccessibilitySummary)
    }

    /// A-1 — the runway chart as one spoken sentence: where you are against the pace line, and where the
    /// current run-rate lands by period end. Money is formatted through `Money.displayString` so the
    /// currency and OMR's three baisa digits survive; `pace` supplies the verdict a sighted user reads
    /// from the gap between the two lines.
    private var runwayAccessibilitySummary: String {
        let money = { (minor: Int64) in Money(amountMinor: minor, currency: model.currency).displayString() }
        let pacePhrase: String
        switch model.pace {
        case .aheadOfBudget:
            pacePhrase = String(localized: "budget.runway.a11y.pace.ahead", defaultValue: "comfortably under the planned pace",
                                comment: "Spoken budget pace verdict: spending is well below the ideal line")
        case .onTrack:
            pacePhrase = String(localized: "budget.runway.a11y.pace.onTrack", defaultValue: "on the planned pace",
                                comment: "Spoken budget pace verdict: spending is at or just under the ideal line")
        case .overspending:
            pacePhrase = String(localized: "budget.runway.a11y.pace.over", defaultValue: "over the planned pace",
                                comment: "Spoken budget pace verdict: spending is above the ideal line")
        }
        return String(
            localized: "budget.runway.a11y.value",
            defaultValue: "Spent \(money(model.spentToDateMinor)) of \(money(model.effectiveCapMinor)), \(pacePhrase). Planned by now: \(money(model.idealAtTodayMinor)). At this rate, \(money(model.projectedEndMinor)) by period end.",
            comment: "Spoken VoiceOver summary of the budget runway chart: spent vs cap, pace verdict, planned-to-date, and projected end-of-period total"
        )
    }

    private func ruleLabel(_ text: String) -> some View {
        Text(text)
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(ThemeTokens.textTertiary)
    }

    /// A quiet manual legend (planned dashed swatch + actual solid swatch). Charts can't render a
    /// dashed-vs-solid legend from a style scale, so we draw it flat, matching the app's other reports.
    private var legend: some View {
        PlanningValueRow {
            legendItem(color: ThemeTokens.textTertiary, dashed: true, label: plannedLabel)
        } value: {
            legendItem(color: ThemeTokens.selectedDebit, dashed: false, label: actualLabel)
        }
    }

    private func legendItem(color: Color, dashed: Bool, label: String) -> some View {
        HStack(spacing: ThemeTokens.spaceXS) {
            LegendDash(color: color, dashed: dashed)
                .frame(width: 18, height: 2)
                .accessibilityHidden(true)
            Text(label)
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    // MARK: - Stat figures (Budget / Spent / Left / Over)

    private var statRow: some View {
        VStack(spacing: ThemeTokens.spaceSM) {
            RunwayStat(title: String(localized: "Budget"), amount: model.effectiveCap, tint: ThemeTokens.textPrimary)
            RunwayStat(title: String(localized: "Spent"), amount: model.spentToDate, tint: ThemeTokens.textPrimary)
            RunwayStat(
                title: String(localized: "Left"),
                amount: model.left,
                tint: model.leftMinor > 0 ? ThemeTokens.selectedCredit : ThemeTokens.textSecondary
            )
            RunwayStat(
                title: String(localized: "Over"),
                amount: model.over,
                tint: model.overMinor > 0 ? ThemeTokens.selectedDebit : ThemeTokens.textSecondary
            )
        }
    }

    // MARK: - Derived render data

    /// Planned line points (major units) — the two ideal-line endpoints.
    private var plannedPoints: [LinePoint] {
        model.idealLine.enumerated().map { idx, p in
            LinePoint(id: idx, date: p.date, value: majorValue(p.amountMinor))
        }
    }

    /// Actual line points (major units): the caller's cumulative series when present, else a straight
    /// climb from `(start, 0)` to the current `(now, spent)` point.
    private var actualPoints: [LinePoint] {
        let source: [RunwayPoint]
        if model.cumulativeActual.isEmpty {
            source = [RunwayPoint(date: model.periodStart, amountMinor: 0, currency: model.currency), model.actualPoint]
        } else {
            // Ensure the solid line reaches the "you are here" dot / Today rule even when the
            // supplied per-day series stops short of now. Dedup when the last point is already at now.
            var series = model.cumulativeActual
            if series.last?.date != model.actualPoint.date {
                series.append(model.actualPoint)
            }
            source = series
        }
        return source.enumerated().map { idx, p in
            LinePoint(id: idx, date: p.date, value: majorValue(p.amountMinor))
        }
    }

    private var plannedLabel: String { String(localized: "Planned") }
    private var actualLabel: String { String(localized: "Actual") }

    private var paceTitle: String {
        switch model.pace {
        case .onTrack:       return String(localized: "On track")
        case .aheadOfBudget: return String(localized: "Ahead of plan")
        case .overspending:  return String(localized: "Spending faster than planned")
        }
    }

    private var paceSymbol: String {
        switch model.pace {
        case .onTrack:       return "checkmark.circle"
        case .aheadOfBudget: return "leaf"
        case .overspending:  return "exclamationmark.circle"
        }
    }

    private var paceTint: Color {
        switch model.pace {
        case .onTrack:       return ThemeTokens.textSecondary
        case .aheadOfBudget: return ThemeTokens.selectedCredit
        case .overspending:  return ThemeTokens.warningText
        }
    }

    /// Major-unit value for charting (e.g. OMR 50.000 → 50.0). Floating point is display-only here;
    /// stored money stays integer minor units.
    private func majorValue(_ minor: Int64) -> Double {
        Double(minor) / Double(model.currency.minorUnitsPerMajor)
    }
}

/// One charted point: a stable index id, a date, and a major-unit value.
private struct LinePoint: Identifiable {
    let id: Int
    let date: Date
    let value: Double
}

/// A tiny dashed/solid line swatch for the manual legend (flat, single color — no gradient).
private struct LegendDash: View {
    let color: Color
    let dashed: Bool

    var body: some View {
        GeometryReader { geo in
            Path { path in
                let y = geo.size.height / 2
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: geo.size.width, y: y))
            }
            .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
        }
    }
}

/// Keep each total together with its currency, even when the row needs two lines.
private struct RunwayStat: View {
    let title: String
    let amount: Money
    let tint: Color

    var body: some View {
        PlanningValueRow {
            Text(title)
                .font(ThemeTokens.fontSubheadline)
                .foregroundStyle(ThemeTokens.textSecondary)
        } value: {
            CurrencyAmount(amount, symbolHeight: 14)
                .font(ThemeTokens.fontBodyMedium.weight(.semibold))
                .foregroundStyle(tint)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(title): \(amount.displayString(showCode: true))"))
    }
}

// MARK: - Previews

private func previewModel(pace kind: RunwayPace, withSeries: Bool = false) -> RunwayModel {
    let cal = ReportingService.reportCalendar
    let start = cal.date(from: DateComponents(year: 2026, month: 6, day: 1))!
    let end = cal.date(from: DateComponents(year: 2026, month: 7, day: 1))!
    let now = cal.date(from: DateComponents(year: 2026, month: 6, day: 16))!   // ~half the period
    let cap: Int64 = 300_000
    let spent: Int64
    switch kind {
    case .onTrack:       spent = 148_000   // ~ideal (150_000)
    case .aheadOfBudget: spent = 90_000    // comfortably under
    case .overspending:  spent = 220_000   // above ideal
    }
    let series: [(date: Date, amountMinor: Int64)]? = withSeries ? [
        (cal.date(from: DateComponents(year: 2026, month: 6, day: 3))!, spent / 4),
        (cal.date(from: DateComponents(year: 2026, month: 6, day: 9))!, spent / 4),
        (cal.date(from: DateComponents(year: 2026, month: 6, day: 14))!, spent / 2),
    ] : nil
    return BudgetRunwayService().runway(
        effectiveCapMinor: cap, spentToDateMinor: spent,
        periodStart: start, periodEnd: end, now: now, currency: .omr,
        perDaySpendMinor: series
    )
}

#Preview("Overspending — Light") {
    ScrollView { BudgetRunwayView(model: previewModel(pace: .overspending, withSeries: true)).padding(ThemeTokens.spaceMD) }
        .background(ThemeTokens.backgroundPrimary)
        .preferredColorScheme(.light)
}

#Preview("On track — Dark") {
    ScrollView { BudgetRunwayView(model: previewModel(pace: .onTrack)).padding(ThemeTokens.spaceMD) }
        .background(ThemeTokens.backgroundPrimary)
        .preferredColorScheme(.dark)
}

#Preview("Ahead of plan — Light") {
    ScrollView { BudgetRunwayView(model: previewModel(pace: .aheadOfBudget)).padding(ThemeTokens.spaceMD) }
        .background(ThemeTokens.backgroundPrimary)
        .preferredColorScheme(.light)
}
