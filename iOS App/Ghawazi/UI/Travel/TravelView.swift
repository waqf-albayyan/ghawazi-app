import SwiftUI

/// Local trips, budgets and exchange rates. Advanced mode adds the rate chart and currency picker.
struct TravelView: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var featureFlags: FeatureFlags
    @StateObject private var model = TravelViewModel()

    @State private var showAddTrip = false
    @State private var showAddRate = false
    @State private var showAddAlert = false

    // PE-005: aggregate once per input change. Keep Money intact for CurrencyAmount.
    @State private var feeCache = FeeDisplayCache()

    // PE-005: the Stepper drives this local value, not `model.feeBasisPoints` directly. The model's
    // `feeBasisPoints` is `@AppStorage` inside an `ObservableObject` — binding the Stepper straight to it
    // re-publishes the whole VM per increment. We mirror it locally, write through on change, and recompute
    // only the fee cache. Seeded from the model on first appear (see `syncFeeBasisPoints`).
    @State private var feeBasisPoints: Int = ForeignFeeService.defaultFeeBasisPoints

    // UI2-36: debounce the Stepper write-through/recompute. Each tick reschedules a short-delay task and
    // cancels the prior one, so holding the Stepper across many increments hits UserDefaults and re-aggregates
    // the fee cache only once — when stepping settles — instead of per tick.
    @State private var feeWriteDebounce: Task<Void, Never>?

    @StateObject private var read = LedgerReadState<[Transaction]>()
    @State private var attempt = 0
    private var isAdvanced: Bool { featureFlags.advancedMode }
    private var homeCurrency: Currency { HomeCurrency.current() }

    var body: some View {
        Form {
            if read.current != nil {
                tripModeSection
                suggestionsSection
                budgetSection
                fxRatesSection
                historyChartSection
                alertsSection
                feeTrackerSection
                if isAdvanced { homeCurrencySection }
            } else if read.phase == .loading {
                ProgressView()
            } else {
                LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
            }
        }
        .navigationTitle(Text("Travel & FX", comment: "Travel screen title"))
        .task(id: attempt) { await load() }
        // PE-005: recompute the fee cache only on the inputs that change the result, never per `body`.
        // UI2-36: debounce the write-through + recompute so rapid stepping doesn't thrash UserDefaults and
        // re-aggregate the fee cache on every tick — coalesce to a single write once stepping settles.
        .onChange(of: feeBasisPoints) { _, newValue in
            feeWriteDebounce?.cancel()
            feeWriteDebounce = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 300_000_000)   // 0.3s
                guard !Task.isCancelled else { return }
                model.feeBasisPoints = newValue   // write the settled Stepper value through to the persisted store
                recomputeFeeCache()
            }
        }
        .onDisappear { feeWriteDebounce?.cancel() }
        .onChange(of: homeCurrency.code) { _, _ in recomputeFeeCache() }
        .onChange(of: model.fxBook) { _, _ in recomputeFeeCache() }
        .onChange(of: model.trips) { _, _ in recomputeFeeCache() }
        .sheet(isPresented: $showAddTrip) {
            TripEditorView(homeCurrencyCode: homeCurrency.code) { model.saveTrip($0) }
        }
        .sheet(isPresented: $showAddRate) {
            FXRateEditorView { base, quote, decimal in model.recordRate(base: base, quote: quote, decimal: decimal) }
        }
        .sheet(isPresented: $showAddAlert) {
            FXAlertEditorView { base, quote, target, dir in model.addAlert(base: base, quote: quote, decimalTarget: target, direction: dir) }
        }
    }

    private func load() async {
        guard let txs = await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty, read: {
            let accounts = try await env.accountRepository.fetchAll(includeArchived: true)
            let currencies = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.currency) })
            let transactions = try await env.repository.fetchAll()
            // Never let the legacy store defaults replace an unreadable travel book with an empty one.
            try Self.check(TripBook.self, key: TripStore.defaultsKey)
            try Self.check(FXRateBook.self, key: FXRateStore.defaultsKey)
            try Self.check([FXTargetAlert].self, key: FXTargetAlertStore.defaultsKey)
            return transactions.filter {
                currencies[$0.accountId] == $0.amount.currency && TripBudgetService.includesDebit($0)
            }
        }) else { return }
        model.reloadStores()
        feeBasisPoints = model.feeBasisPoints
        model.setTransactions(txs, homeCurrencyCode: homeCurrency.code)
        recomputeFeeCache()
    }

    private static func check<T: Decodable>(_ type: T.Type, key: String) throws {
        if case .failed(let error) = DefaultsJSON.read(type, forKey: key) { throw error }
    }

    private func recomputeFeeCache() {
        let total = model.totalEstimatedFee(homeCurrency: homeCurrency)
        let summaries = model.feeSummaries(homeCurrency: homeCurrency)
        feeCache = FeeDisplayCache(total: total, summaries: summaries)
    }

    // MARK: - Trip mode (task 85)

    private var tripModeSection: some View {
        Section {
            if let trip = model.activeTrip {
                activeTripRow(trip)
            }
            ForEach(model.trips.all) { trip in
                NavigationLink {
                    TripDetailView(trip: trip, model: model)
                } label: {
                    tripRow(trip)
                }
            }
            .onDelete { indexSet in
                let all = model.trips.all
                indexSet.map { all[$0].id }.forEach { model.deleteTrip(id: $0) }
            }
            Button { showAddTrip = true } label: { Label("Add trip", systemImage: "airplane") }
        } header: {
            Text("Trips")
        } footer: {
            Text("Track spending while you travel. A trip groups spend in its currency over your travel dates — and it always works offline.")
        }
    }

    private func activeTripRow(_ trip: Trip) -> some View {
        PlanningValueRow(icon: MuscatIcon(systemName: "airplane", tone: .mint)) {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text("On a trip", comment: "Active trip mode banner").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                Text(trip.name).font(ThemeTokens.fontBodyMedium).lineLimit(nil)
            }
        } value: {
            CurrencyAmount(model.budgetProgress(for: trip).spent, symbolHeight: 15)
                .font(ThemeTokens.fontBodyMedium.weight(.semibold))
        }
        .accessibilityElement(children: .combine)
    }

    private func tripRow(_ trip: Trip) -> some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            MuscatIcon(systemName: "suitcase", tone: .sky)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(trip.name).font(ThemeTokens.fontBodyMedium).lineLimit(nil)
                Text("\(trip.tripCurrencyCode) · \(DisplayDate.abbreviated(trip.dateRange.lowerBound, preference: featureFlags.calendarPreference))")
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Auto trip detection (task 91)

    @ViewBuilder private var suggestionsSection: some View {
        if !model.suggestions.isEmpty {
            Section {
                ForEach(model.suggestions) { s in
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text("Possible trip detected", comment: "Auto trip detection title").font(ThemeTokens.fontBodyMedium)
                        Text("\(s.transactionCount) payments in \(s.tripCurrencyCode)")
                            .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: ThemeTokens.spaceSM) { suggestionActions(s) }
                            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) { suggestionActions(s) }
                        }
                    }
                    .padding(.vertical, ThemeTokens.spaceXS)
                }
            } header: {
                Text("Detected")
            } footer: {
                Text("Ghawazi noticed a run of spending in a foreign currency. Confirm to start tracking it as a trip.")
            }
        }
    }

    @ViewBuilder private func suggestionActions(_ suggestion: TripSuggestion) -> some View {
        Button("Add trip") {
            let name = String(localized: "travel.suggestedName", defaultValue: "\(suggestion.tripCurrencyCode) trip")
            model.acceptSuggestion(suggestion, name: name)
        }
        .buttonStyle(.borderedProminent).tint(ThemeTokens.brand)
        Button("Dismiss") { model.dismissSuggestion(suggestion) }.buttonStyle(.bordered)
    }

    // MARK: - Per-trip budget (task 86)

    @ViewBuilder private var budgetSection: some View {
        if let trip = model.activeTrip {
            Section {
                TripBudgetSummaryView(progress: model.budgetProgress(for: trip))
            } header: {
                Text("Trip budget")
            }
        }
    }

    // MARK: - FX rates (manual/optional)

    private var fxRatesSection: some View {
        Section {
            ForEach(model.fxBook.all) { rate in
                PlanningValueRow {
                    Text(rate.pairKey).font(ThemeTokens.fontBodyMedium)
                } value: {
                    // M-10: locale-aware number formatting (not "%.6g") so Arabic-Indic digits render
                    // consistently with the Money amounts around it.
                    Text(rate.displayRate.formatted(.number.precision(.significantDigits(1...6))))
                        .monospacedDigit().foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            Button { showAddRate = true } label: { Label("Add rate", systemImage: "plus") }
        } header: {
            Text("Exchange rates")
        } footer: {
            Text("Enter rates yourself — Ghawazi never needs the internet for this. Rates power the foreign-fee estimate and the rate chart.")
        }
    }

    // MARK: - Historical FX-rate chart (task 88, Advanced)

    @ViewBuilder private var historyChartSection: some View {
        if !model.fxBook.pairs.isEmpty {
            Section {
                if isAdvanced {
                    ForEach(model.fxBook.pairs, id: \.self) { pair in
                        let parts = pair.split(separator: "/")
                        if parts.count == 2 {
                            FXHistoryChart(pair: pair, rates: model.rateHistory(base: String(parts[0]), quote: String(parts[1])))
                        }
                    }
                } else {
                    Text("Turn on Advanced mode in Settings to chart how your entered rates moved over time.")
                        .font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.textSecondary)
                }
            } header: {
                Text("Rate history")
            }
        }
    }

    // MARK: - Target alerts (task 87)

    private var alertsSection: some View {
        Section {
            ForEach(model.alerts) { alert in
                let met = model.triggeredAlerts.contains { $0.id == alert.id }
                PlanningValueRow {
                    VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                        Text(alert.pairKey).font(ThemeTokens.fontBodyMedium)
                        // M-10: locale-aware formatting (not the "%.6g" specifier, which always emits
                        // ASCII digits) so the target rate matches the Arabic-Indic digits of the Money
                        // amounts on the same screen.
                        let target = alert.targetRate.formatted(.number.precision(.significantDigits(1...6)))
                        Text(alert.direction == .atOrAbove ? "≥ \(target)" : "≤ \(target)")
                            .font(ThemeTokens.fontCaption).monospacedDigit()
                            .foregroundStyle(ThemeTokens.textSecondary)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                } value: {
                    if met {
                        Label("Reached", systemImage: "checkmark.circle.fill")
                            .font(ThemeTokens.fontCallout).foregroundStyle(ThemeTokens.brand)
                    }
                }
                .accessibilityElement(children: .combine)
            }
            .onDelete { indexSet in indexSet.map { model.alerts[$0].id }.forEach { model.deleteAlert(id: $0) } }
            Button { showAddAlert = true } label: { Label("Add target", systemImage: "bell") }
        } header: {
            Text("Rate alerts")
        } footer: {
            Text("Watch a pair and get a heads-up when it hits your target rate. Checked against the rates you enter.")
        }
    }

    // MARK: - Foreign-fee tracker (task 89)

    private var feeTrackerSection: some View {
        Section {
            if let total = feeCache.total {
                PlanningValueRow(icon: MuscatIcon(systemName: "creditcard", tone: .honey)) {
                    Text("Estimated fees", comment: "Foreign fee total label")
                } value: {
                    CurrencyAmount(total, symbolHeight: 15)
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.selectedDebit)
                }
                .accessibilityElement(children: .combine)
            }
            Stepper(value: $feeBasisPoints, in: 0...1000, step: 25) {
                // M-10: locale-aware formatting (not the "%.2f" specifier, which always emits ASCII
                // digits). New key — the old auto-key "Fee rate: %.2f%%" was specifier-shaped.
                Text(String(format: String(localized: "travel.feeRate", defaultValue: "Fee rate: %@%%"),
                            (Double(feeBasisPoints) / 100).formatted(.number.precision(.fractionLength(2)))))
                    .monospacedDigit()
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(feeCache.summaries) { summary in
                PlanningValueRow {
                    Text(verbatim: "\(summary.foreignCurrency.code) (\(summary.count.formatted()))")
                        .font(ThemeTokens.fontCallout).monospacedDigit()
                        .environment(\.layoutDirection, .leftToRight)
                } value: {
                    if let fee = summary.estimatedFee {
                        CurrencyAmount(fee, symbolHeight: 14)
                            .font(ThemeTokens.fontBodyMedium).foregroundStyle(ThemeTokens.textSecondary)
                    } else {
                        Text("no rate").font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textTertiary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("Foreign fees")
        } footer: {
            Text("An estimate of the markup on your foreign-currency spending, using your fee rate and the exchange rates you entered.")
        }
    }

    // MARK: - Multi-home-currency switch (task 90, Advanced)

    private var homeCurrencySection: some View {
        Section {
            HomeCurrencyPicker()
        } header: {
            Text("Home currency")
        } footer: {
            Text("The currency everything converts back to. Changing it never alters your stored transactions — each keeps its own currency.")
        }
    }
}

// MARK: - Foreign-fee display cache (PE-005)

private struct FeeDisplayCache {
    var total: Money?
    var summaries: [ForeignFeeSummary] = []
}

// MARK: - Small reusable rows

/// The advanced home-currency picker — writes through `HomeCurrency` (the nonisolated mirror) so pure
/// services read the same value.
private struct HomeCurrencyPicker: View {
    @State private var code: String = HomeCurrency.current().code
    var body: some View {
        Picker(selection: $code) {
            ForEach(HomeCurrency.suggestedCodes, id: \.self) { Text($0).tag($0) }
        } label: {
            Text("Home currency")
        }
        .onChange(of: code) { _, newValue in HomeCurrency.set(newValue) }
    }
}
