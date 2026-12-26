// Supporting views for the Travel & FX hub: budget summary, rate chart, trip detail, editors.
import SwiftUI
import Charts

// MARK: - Per-trip budget summary (task 86)

/// A calm read-out of trip budget + daily-allowance pacing. Flat brand bar (no gradients). Pure inputs.
struct TripBudgetSummaryView: View {
    let progress: TripBudgetProgress

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow {
                Text("Spent", comment: "Trip budget spent label").foregroundStyle(ThemeTokens.textSecondary)
            } value: {
                CurrencyAmount(progress.spent, symbolHeight: 18)
                    .font(ThemeTokens.fontTitle3.weight(.semibold))
            }
            if let budget = progress.budget, let bp = progress.progressBasisPoints {
                ProgressView(value: Double(bp), total: 10_000)
                    .tint(progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.brand)
                PlanningValueRow {
                    Text("Budget", comment: "Trip budget total label").foregroundStyle(ThemeTokens.textSecondary)
                } value: {
                    CurrencyAmount(budget, symbolHeight: 15).font(ThemeTokens.fontBodyMedium)
                }
                if let remaining = progress.remaining {
                    PlanningValueRow {
                        (progress.isOverBudget ? Text("Over by", comment: "Over budget") : Text("Remaining", comment: "Remaining budget"))
                            .foregroundStyle(ThemeTokens.textSecondary)
                    } value: {
                        let magnitude = remaining.amountMinor < 0
                            ? Money(amountMinor: -remaining.amountMinor, currency: remaining.currency)
                            : remaining
                        CurrencyAmount(magnitude, symbolHeight: 15)
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(progress.isOverBudget ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                    }
                }
            }
            if let allowance = progress.dailyAllowance {
                Divider()
                PlanningValueRow {
                    Text("Daily allowance", comment: "Per-day allowance").foregroundStyle(ThemeTokens.textSecondary)
                } value: {
                    CurrencyAmount(allowance, symbolHeight: 15).font(ThemeTokens.fontBodyMedium)
                }
                PlanningValueRow {
                    Text("Average per day", comment: "Average daily spend").foregroundStyle(ThemeTokens.textSecondary)
                } value: {
                    CurrencyAmount(progress.averagePerDay, symbolHeight: 15)
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(progress.isOverDailyPace ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                }
            }
        }
    }
}

// MARK: - Historical FX-rate chart (task 88)

/// A flat line of an entered rate's history. Display-only `Double`s; the stored rate stays integer micros.
struct FXHistoryChart: View {
    let pair: String
    let rates: [ExchangeRate]

    private struct Point: Identifiable { let id = UUID(); let date: Date; let value: Double }

    var body: some View {
        let points = rates.map { Point(date: $0.asOf, value: $0.displayRate) }
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            Text(pair).font(ThemeTokens.fontSubheadline.weight(.semibold)).foregroundStyle(ThemeTokens.textSecondary)
            if points.count < 2 {
                Text("Add more rates over time to see a trend.")
                    .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textTertiary)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("Date", p.date), y: .value("Rate", p.value))
                        .foregroundStyle(ThemeTokens.brand)
                    PointMark(x: .value("Date", p.date), y: .value("Rate", p.value))
                        .foregroundStyle(ThemeTokens.brand)
                }
                .frame(height: 160)
                // A11Y: Swift Charts DOES emit a default accessibility element per mark, but for a rate
                // line that means stepping through every point hearing bare `Double`s — no currency
                // pair, no direction, no sense of the trend. A chart-level sentence states what a
                // sighted user reads at a glance. (Corrected 2026-08-05, audit A-1: this comment used to
                // claim Swift Charts "renders no accessible content on its own", which is not true and
                // contradicted the accurate note in NetWorthTrendView.swift. The reason for labelling is
                // quality of output, not its absence.)
                .accessibilityLabel(String(localized: "travel.fxChart.a11y.label", defaultValue: "\(pair) rate history", comment: "Accessibility label for the FX rate history chart"))
                .accessibilityValue(fxTrendDescription(points))
            }
        }
    }

    /// A11Y: first/last plotted rate as a spoken sentence, standing in for the line chart's shape.
    private func fxTrendDescription(_ points: [Point]) -> String {
        guard let first = points.first, let last = points.last else { return "" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 4
        let firstValue = formatter.string(from: NSNumber(value: first.value)) ?? String(first.value)
        let lastValue = formatter.string(from: NSNumber(value: last.value)) ?? String(last.value)
        return String(
            localized: "travel.fxChart.a11y.value",
            defaultValue: "From \(firstValue) to \(lastValue)",
            comment: "Accessibility value for the FX rate history chart: first and last plotted rate"
        )
    }
}

// MARK: - Trip detail (task 85 + 86)

struct TripDetailView: View {
    let trip: Trip
    @ObservedObject var model: TravelViewModel

    var body: some View {
        Form {
            Section {
                PlanningValueRow(icon: MuscatIcon(systemName: "suitcase", tone: .sky)) {
                    Text(trip.name).font(ThemeTokens.fontBodyMedium).lineLimit(nil)
                } value: {
                    VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                        Text("Days", comment: "Trip day count")
                            .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                        Text(trip.dayCount().formatted()).monospacedDigit()
                    }
                }
                .accessibilityElement(children: .combine)
            }
            Section {
                TripBudgetSummaryView(progress: model.budgetProgress(for: trip))
            } header: {
                Text("Budget")
            }
        }
        .navigationTitle(Text(trip.name))
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Editors

/// Create a trip with an optional budget and daily allowance.
struct TripEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let homeCurrencyCode: String
    let onSave: (Trip) -> Void

    @State private var name: String = ""
    @State private var currencyCode: String = "AED"
    @State private var start = Date()
    @State private var end = Calendar.current.date(byAdding: .day, value: 7, to: Date()) ?? Date()
    @State private var budgetText: String = ""
    @State private var allowanceText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Trip name", text: $name)
                    Picker(selection: $currencyCode) {
                        ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) }
                    } label: { Text("Currency") }
                    DatePicker("Start", selection: $start, displayedComponents: .date)
                    DatePicker("End", selection: $end, in: start..., displayedComponents: .date)
                }
                Section {
                    TextField("Total budget", text: $budgetText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                    TextField("Daily allowance", text: $allowanceText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                } header: {
                    Text("Budget (optional)")
                }
            }
            .navigationTitle(Text("New trip"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .keyboardDismissToolbar()
        }
    }

    private func save() {
        let currency = Currency(code: currencyCode)
        let budgetMinor = (try? Money(decimalString: budgetText, currency: currency))?.amountMinor
        let allowanceMinor = (try? Money(decimalString: allowanceText, currency: currency))?.amountMinor
        let trip = Trip(
            name: name.trimmingCharacters(in: .whitespaces),
            tripCurrencyCode: currencyCode,
            homeCurrencyCode: homeCurrencyCode,
            startDate: start,
            endDate: max(start, end),
            budgetMinor: budgetMinor,
            dailyAllowanceMinor: allowanceMinor
        )
        onSave(trip)
        dismiss()
    }
}

/// Enter an FX rate manually.
struct FXRateEditorView: View {
    @Environment(\.dismiss) private var dismiss
    /// Returns true on a valid save.
    let onSave: (_ base: String, _ quote: String, _ decimal: String) -> Bool

    @State private var base = "USD"
    @State private var quote = "OMR"
    @State private var rateText = ""
    @State private var error = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(selection: $base) { ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) } } label: { Text("From") }
                    Picker(selection: $quote) { ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) } } label: { Text("To") }
                    TextField("Rate", text: $rateText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                } footer: {
                    if base == quote { Text("Pick two different currencies.").foregroundStyle(ThemeTokens.semanticDebit) }
                    else if error { Text("Enter a valid positive rate.").foregroundStyle(ThemeTokens.semanticDebit) }
                    else { Text("How many units of the second currency one unit of the first buys.") }
                }
            }
            .navigationTitle(Text("Add rate"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if onSave(base, quote, rateText) { dismiss() } else { error = true } }
                        .disabled(base == quote)
                }
            }
            .keyboardDismissToolbar()
        }
    }
}

/// Create an FX target alert.
struct FXAlertEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let onSave: (_ base: String, _ quote: String, _ target: String, _ dir: FXTargetAlert.Direction) -> Bool

    @State private var base = "USD"
    @State private var quote = "OMR"
    @State private var targetText = ""
    @State private var direction: FXTargetAlert.Direction = .atOrAbove
    @State private var error = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(selection: $base) { ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) } } label: { Text("From") }
                    Picker(selection: $quote) { ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) } } label: { Text("To") }
                    Picker(selection: $direction) {
                        Text("At or above").tag(FXTargetAlert.Direction.atOrAbove)
                        Text("At or below").tag(FXTargetAlert.Direction.atOrBelow)
                    } label: { Text("Notify when") }
                    TextField("Target rate", text: $targetText).keyboardType(.decimalPad)
                        .numericFieldAlignment()
                } footer: {
                    if base == quote { Text("Pick two different currencies.").foregroundStyle(ThemeTokens.semanticDebit) }
                    else if error { Text("Enter a valid positive target.").foregroundStyle(ThemeTokens.semanticDebit) }
                }
            }
            .navigationTitle(Text("Rate alert"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if onSave(base, quote, targetText, direction) { dismiss() } else { error = true } }
                        .disabled(base == quote)
                }
            }
            .keyboardDismissToolbar()
        }
    }
}
