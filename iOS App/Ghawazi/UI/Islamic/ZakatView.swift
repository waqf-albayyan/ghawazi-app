// Category 1 — Islamic & regional finance hub: zakat calculator, nisab/hawl status, gold holdings,
// sadaqah log, seasonal envelopes, and gold goals.
//
// Tracking-first, offline-first, deterministic: every figure comes from `ZakatCalculator` /
// `HawlClock` / `SadaqahService` / `EnvelopeScheduler`, money stays integer minor units, the metal
// price is a manual input (no network), and there is no AI anywhere. **Free feature** — no entitlement
// gate. Brand is flat deep Omani green; no gradients.
import SwiftUI

struct ZakatView: View {
    @ObservedObject var store: IslamicFinanceStore
    /// S12 — editable niṣāb weights (gold/silver grams). Observed so edits recompute the threshold.
    @ObservedObject var nisabSettings: NisabSettingsStore
    /// Live liquid balances per currency (cash + bank), supplied by the tab shell so this screen needs no
    /// repository of its own. Used as the zakatable cash base.
    let liquidByCurrency: [Currency: Money]
    /// The currency to compute zakat in (the user's primary). Defaults to OMR.
    var currency: Currency = .omr

    @Environment(\.locale) private var locale

    private let calculator = ZakatCalculator()
    private let hawl = HawlClock()
    private let sadaqahService = SadaqahService()

    @State private var showGoldPriceEntry = false
    @State private var showSilverPriceEntry = false
    @State private var showNisabWeightsEditor = false   // S12
    @State private var showLogDonation = false          // FEAT-151
    @State private var showMetalHoldings = false        // FEAT-152

    // NF-089: extra zakatable-base inputs the user edits inline (kept in-view; the base figure is
    // recomputed deterministically, never persisted off-device here). Plain decimal strings parsed via
    // `Money.parse` so the 3-decimal OMR scale is honoured and no `Double` enters the calc.
    @State private var otherZakatableText: String = ""
    @State private var deductibleLiabilitiesText: String = ""

    // PE-001: cache the full zakat aggregation instead of recomputing `metalsValueMinor(…)` +
    // `compute(…)` over every holding on each body pass. `store` is `@ObservedObject`, so without this an
    // unrelated `IslamicFinanceStore` mutation (e.g. a sadaqah edit) re-runs the whole aggregation. We
    // recompute only via `.onChange` of the genuine inputs (holdings / prices / currency / the NF-089
    // fields) and on first appearance.
    @State private var cachedZakatResult: ZakatResult?

    // NF-087: one-shot, session-scoped suppression of the "you crossed the nisab — start the hawl clock?"
    // prompt, so dismissing it doesn't re-nag on the next recompute. The durable anchor is
    // `store.hawlStart`: once started, the prompt never shows again.
    @State private var hawlPromptDismissed = false

    // MARK: - Derived (cheap, price-only)

    private var goldPrice: MetalPrice? { store.price(for: .gold, currency: currency) }
    private var silverPrice: MetalPrice? { store.price(for: .silver, currency: currency) }

    /// The nisab threshold to compare wealth against. Classical fiqh uses the LOWER of the gold and
    /// silver nisab (the silver nisab is usually far cheaper), since the lower threshold catches more
    /// liability — using gold alone under-detects zakat. When only one price is set, that metal's nisab
    /// is used; when both are set, the smaller value wins.
    private var nisabMinor: Int64 {
        let candidates = [
            goldPrice?.nisabValue(milligrams: nisabSettings.goldMilligrams)?.amountMinor,
            silverPrice?.nisabValue(milligrams: nisabSettings.silverMilligrams)?.amountMinor
        ]
            .compactMap { $0 }
            .filter { $0 > 0 }
        return candidates.min() ?? 0
    }

    /// At least one nisab anchor (gold or silver) price is available.
    private var hasAnchorPrice: Bool { nisabMinor > 0 }

    // NF-094: which metal's nisab value is the binding (lower) anchor, for the transparency disclosure.
    private var bindingNisabMetal: PreciousMetal? {
        // Map each price to a strictly-positive nisab value for the user's chosen grams, or nil when
        // absent/zero. Uses the SAME edited weights as `nisabMinor` so the binding anchor never disagrees
        // with the threshold actually used.
        func positiveNisab(_ price: MetalPrice?, _ mg: Int64) -> Int64? {
            guard let v = price?.nisabValue(milligrams: mg)?.amountMinor, v > 0 else { return nil }
            return v
        }
        let g = positiveNisab(goldPrice, nisabSettings.goldMilligrams)
        let s = positiveNisab(silverPrice, nisabSettings.silverMilligrams)
        switch (g, s) {
        case let (.some(gv), .some(sv)): return sv <= gv ? .silver : .gold
        case (.some, .none): return .gold
        case (.none, .some): return .silver
        default: return nil
        }
    }

    // NF-089: parse the inline adjustment fields to minor units (empty / invalid → 0, never crashes).
    private var otherZakatableMinor: Int64 {
        (try? Money.parse(otherZakatableText, currency: currency).money.amountMinor).map { max(0, $0) } ?? 0
    }
    private var deductibleLiabilitiesMinor: Int64 {
        (try? Money.parse(deductibleLiabilitiesText, currency: currency).money.amountMinor).map { max(0, $0) } ?? 0
    }

    /// Build the pure zakat input from current state. Pure — safe to call off the body.
    private func makeZakatInput() -> ZakatInput {
        let cashMinor = liquidByCurrency[currency]?.amountMinor ?? 0
        let metalsMinor = calculator.metalsValueMinor(holdings: store.metalHoldings,
                                                      prices: store.metalPrices, currency: currency)
        return ZakatInput(
            currency: currency,
            cashAndEquivalentsMinor: cashMinor,
            metalsValueMinor: metalsMinor,
            otherZakatableMinor: otherZakatableMinor,            // NF-089
            deductibleLiabilitiesMinor: deductibleLiabilitiesMinor, // NF-089
            nisabValueMinor: nisabMinor
        )
    }

    /// PE-001: recompute the cached result and run the NF-087 nisab-crossing detection.
    private func recomputeZakat() {
        let result = calculator.compute(makeZakatInput())
        cachedZakatResult = result
        // NF-087: when wealth drops back below the nisab, re-arm the prompt so a future crossing nudges
        // the user again. While at/above nisab with the clock unstarted, `shouldPromptStartHawl` shows it.
        if !result.meetsNisab {
            hawlPromptDismissed = false
        }
    }

    /// The current result, recomputing lazily if the cache is cold (first body pass before `.onAppear`).
    private var zakatResult: ZakatResult {
        cachedZakatResult ?? calculator.compute(makeZakatInput())
    }

    private var zakatPaidThisYear: Money {
        sadaqahService.zakatPaid(entries: store.sadaqah, currency: currency)
    }

    // NF-087: show the auto-start prompt when wealth has crossed the nisab but the hawl clock is unstarted
    // and the user hasn't dismissed the nudge this session.
    private var shouldPromptStartHawl: Bool {
        store.hawlStart == nil && hasAnchorPrice && zakatResult.meetsNisab && !hawlPromptDismissed
    }

    var body: some View {
        NavigationStack {
            List {
                if shouldPromptStartHawl { hawlStartPrompt }   // NF-087
                zakatSection
                if hasAnchorPrice { adjustmentsSection }       // NF-089
                if hasAnchorPrice { nisabAnchorSection }       // NF-094
                nisabHawlSection
                charitySection
            }
            .muscatPage()
            .navigationTitle("Zakat & charity")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { showGoldPriceEntry = true } label: {
                            Label("Set gold price", systemImage: "scalemass")
                        }
                        Button { showSilverPriceEntry = true } label: {
                            Label("Set silver price", systemImage: "scalemass")
                        }
                    } label: {
                        Label("Set metal price", systemImage: "scalemass")
                    }
                }
            }
            .keyboardDismissToolbar()
            .sheet(isPresented: $showGoldPriceEntry) {
                MetalPriceEntryView(store: store, metal: .gold, currency: currency)
            }
            .sheet(isPresented: $showSilverPriceEntry) {
                MetalPriceEntryView(store: store, metal: .silver, currency: currency)
            }
            .sheet(isPresented: $showNisabWeightsEditor) {
                NisabWeightsEditorView(settings: nisabSettings)
            }
            .sheet(isPresented: $showLogDonation) {              // FEAT-151
                SadaqahEntryFormView(store: store, currency: currency)
            }
            .sheet(isPresented: $showMetalHoldings) {            // FEAT-152
                MetalHoldingsView(store: store, currency: currency)
            }
            // PE-001: recompute the cached aggregation only when a genuine input changes.
            .onAppear { recomputeZakat() }
            .onChange(of: store.metalHoldings) { _, _ in recomputeZakat() }
            .onChange(of: store.metalPrices) { _, _ in recomputeZakat() }
            .onChange(of: store.hawlStart) { _, _ in recomputeZakat() }
            .onChange(of: otherZakatableText) { _, _ in recomputeZakat() }
            .onChange(of: deductibleLiabilitiesText) { _, _ in recomputeZakat() }
            // S12 (PE-001 cache invalidation): editing the nisab weights must recompute the cached result
            // or the displayed nisab/zakat would stay stale until another input changes.
            .onChange(of: nisabSettings.goldMilligrams) { _, _ in recomputeZakat() }
            .onChange(of: nisabSettings.silverMilligrams) { _, _ in recomputeZakat() }
            // B2: the liquid cash base is supplied asynchronously by the tab shell; recompute when it
            // lands (or changes) so the zakatable wealth reflects the user's real cash, not a stale 0.
            .onChange(of: liquidByCurrency) { _, _ in recomputeZakat() }
        }
    }

    // MARK: - NF-087: auto-start hawl on nisab crossing

    @ViewBuilder private var hawlStartPrompt: some View {
        Section {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                Text("Your wealth just passed the nisab")
                    .font(ThemeTokens.fontBodyMedium)
                Text("Zakat falls due one lunar year after your wealth first crosses the nisab. Start the hawl clock now so you don't miss the anchor date.")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                HStack {
                    Button("Start the hawl clock") {
                        guard store.startHawl() else { return }
                        hawlPromptDismissed = true
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(ThemeTokens.brand)
                    Button("Not now") { hawlPromptDismissed = true }
                        .buttonStyle(.bordered)
                        .tint(ThemeTokens.brand)
                }
            }
            .padding(.vertical, ThemeTokens.spaceXS)
        }
    }

    // MARK: - Zakat result

    @ViewBuilder private var zakatSection: some View {
        Section {
            if !hasAnchorPrice {
                // Without a manual price there is no nisab threshold — prompt for it (offline, optional).
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    Text("Set today's gold price to calculate")
                        .font(ThemeTokens.fontBodyMedium)
                    Text("Zakat needs a current gold or silver price to set the nisab threshold. Enter it once; nothing leaves your device.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                    Button("Set gold price") { showGoldPriceEntry = true }
                        .buttonStyle(.borderedProminent)
                        .tint(ThemeTokens.brand)
                    Button("Set silver price") { showSilverPriceEntry = true }
                        .buttonStyle(.bordered)
                        .tint(ThemeTokens.brand)
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            } else {
                amountRow(titleKey: "Zakatable wealth", money: zakatResult.netZakatableBase)
                amountRow(titleKey: "Nisab threshold", money: zakatResult.nisab)
                PlanningValueRow(icon: MuscatIcon(systemName: "heart", tone: .mint)) {
                    Text("Zakat due (2.5%)").font(ThemeTokens.fontBodyMedium)
                } value: {
                    CurrencyAmount(zakatResult.zakatDue, symbolHeight: 18)
                        .font(ThemeTokens.fontTitle3.weight(.semibold))
                        .foregroundStyle(zakatResult.meetsNisab ? ThemeTokens.brand : ThemeTokens.textSecondary)
                }
                if !zakatResult.meetsNisab {
                    Text("Below nisab — no zakat due this cycle.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                if zakatPaidThisYear.amountMinor > 0 {
                    amountRow(titleKey: "Zakat paid this year", money: zakatPaidThisYear)
                }
                // NF-092: deterministic "paid X of Y due (Z remaining)" progress, when zakat is owed.
                if zakatResult.meetsNisab, zakatResult.zakatDue.amountMinor > 0 {
                    zakatProgressView
                }
            }
        } header: {
            Text("Zakat al-mal")
        }
    }

    // MARK: - NF-092: zakat-payment progress against the year's obligation

    @ViewBuilder private var zakatProgressView: some View {
        let due = zakatResult.zakatDue.amountMinor
        let paid = min(zakatPaidThisYear.amountMinor, due)                 // clamp so the bar never overfills
        let remainingMinor = max(0, due - zakatPaidThisYear.amountMinor)
        let remaining = Money(amountMinor: remainingMinor, currency: currency)
        let fraction = due > 0 ? Double(paid) / Double(due) : 0
        let complete = remainingMinor == 0
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            PlanningValueRow {
                Text("Zakat progress").font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            } value: {
                if complete {
                    Text("Fully paid")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.brand)
                } else {
                    HStack(spacing: 4) {
                        Text("Remaining").font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                        CurrencyAmount(remaining, symbolHeight: 13)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                }
            }
            ProgressView(value: fraction)
                .tint(ThemeTokens.brand)
                .accessibilityLabel(Text("Zakat paid this year"))
                .accessibilityValue(Text("\(Int((fraction * 100).rounded())) percent"))
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }

    // MARK: - NF-089: full zakatable-base inputs

    @ViewBuilder private var adjustmentsSection: some View {
        Section {
            adjustmentRow(titleKey: "Other zakatable assets", text: $otherZakatableText)
            adjustmentRow(titleKey: "Short-term debts to deduct", text: $deductibleLiabilitiesText)
        } header: {
            Text("Adjustments")
        } footer: {
            Text("Add investments, crypto or business stock as other zakatable assets, and subtract debts due within the year. Cash and metals are already counted. Nothing leaves your device.")
        }
    }

    @ViewBuilder private func adjustmentRow(titleKey: LocalizedStringKey, text: Binding<String>) -> some View {
        HStack {
            Text(titleKey)
            Spacer()
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
            Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    // MARK: - NF-094: gold/silver split & nisab-anchor transparency

    @ViewBuilder private var nisabAnchorSection: some View {
        Section {
            // NF-093: calm staleness nudge near the metals input. If a metal price the user entered is
            // stale, surface one tappable "gold price set N days ago — update?" line that reopens its
            // price-entry sheet. Offline-only, deterministic (derived from the manual `asOf`), no gate.
            stalenessNudgeRow(for: .gold)
            stalenessNudgeRow(for: .silver)
            // Which anchor is binding and why (lower of the two thresholds catches more liability).
            if let anchor = bindingNisabMetal {
                HStack {
                    Text("Nisab anchor")
                    Spacer()
                    Text(anchorLabel(for: anchor))
                        .foregroundStyle(ThemeTokens.brand)
                }
            }
            // Per-metal nisab valuation, so a scholar/user can audit which figure was used. Uses the
            // user's edited grams (S12) for both the displayed weight and the value.
            if let g = goldPrice, let gv = g.nisabValue(milligrams: nisabSettings.goldMilligrams) {
                nisabAnchorRow(metal: .gold, milligrams: nisabSettings.goldMilligrams, value: gv,
                               isBinding: bindingNisabMetal == .gold)
            }
            if let s = silverPrice, let sv = s.nisabValue(milligrams: nisabSettings.silverMilligrams) {
                nisabAnchorRow(metal: .silver, milligrams: nisabSettings.silverMilligrams, value: sv,
                               isBinding: bindingNisabMetal == .silver)
            }
            // Fine-weight valuation of the user's own holdings feeding the base.
            if !store.metalHoldings.isEmpty {
                let metalsMinor = calculator.metalsValueMinor(holdings: store.metalHoldings,
                                                              prices: store.metalPrices, currency: currency)
                amountRow(titleKey: "Your metals (fine value)",
                          money: Money(amountMinor: metalsMinor, currency: currency))
                let missing = calculator.metalsMissingPrice(holdings: store.metalHoldings,
                                                            prices: store.metalPrices, currency: currency)
                if !missing.isEmpty {
                    Text("Some holdings are excluded — no price set for: \(missing.map { $0.displayName(locale: locale) }.joined(separator: ", ")).")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.warningText)
                }
            }
            // FEAT-152: manage the user's own gold/silver holdings (upsertHolding existed with no entry UI).
            Button {
                showMetalHoldings = true
            } label: {
                Label("My gold & silver", systemImage: "circle.hexagongrid")
            }
            .tint(ThemeTokens.brand)
            // S12: in-context control to edit the gold/silver nisab weights.
            Button {
                showNisabWeightsEditor = true
            } label: {
                Label("Edit nisab weights", systemImage: "slider.horizontal.3")
            }
            .tint(ThemeTokens.brand)
        } header: {
            Text("Nisab basis")
        } footer: {
            Text("The lower of the gold and silver nisab is used, so zakat is detected as early as classical fiqh requires. The standard weights are 85 g gold and 595 g silver — edit them if you follow a different fiqh opinion.")
        }
    }

    @ViewBuilder private func nisabAnchorRow(metal: PreciousMetal, milligrams: Int64, value: Money, isBinding: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(metal.displayName(locale: locale))
                Text(Self.gramsLabel(milligrams: milligrams))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            CurrencyAmount(value, symbolHeight: 14)
                .foregroundStyle(isBinding ? ThemeTokens.brand : ThemeTokens.textSecondary)
            // NF-093 hook: surface a calm staleness hint where a metal price drives a figure.
            if let price = store.price(for: metal, currency: currency), price.isStale() {
                Image(systemName: "clock.badge.exclamationmark")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.semanticWarning)
                    .accessibilityLabel(Text("Price may be out of date"))
            }
            // S11: always-available manual refresh. Reopens the existing price-entry sheet (now prefilled
            // with the current figure), so updating today's price is one tap regardless of staleness.
            Button {
                openPriceEntry(for: metal)
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.brand)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Update \(metal.displayName(locale: locale)) price"))
            .accessibilityHint(Text("Reopens the \(metal.displayName(locale: locale)) price entry"))
        }
    }

    // S11: single place that maps a metal to the correct existing entry sheet flag, reused by both the
    // per-row "Update price" button and the NF-093 staleness nudge row. No new sheet/state is introduced.
    private func openPriceEntry(for metal: PreciousMetal) {
        if metal == .silver { showSilverPriceEntry = true } else { showGoldPriceEntry = true }
    }

    /// Format integer milligrams as a grams label, e.g. 85_000 → "85 g", 87_500 → "87.5 g".
    /// The localized short gram unit ("g" / "غ"), so weights read correctly in Arabic.
    static var gramUnit: String { String(localized: "unit.gram.short", defaultValue: "g") }

    static func gramsLabel(milligrams: Int64) -> String {
        let whole = milligrams / 1_000
        let frac = milligrams % 1_000
        if frac == 0 { return "\(whole) \(gramUnit)" }
        var f = String(format: "%03d", frac)
        while f.hasSuffix("0") { f.removeLast() }
        return "\(whole).\(f) \(gramUnit)"
    }

    /// Like `gramsLabel` but without the unit suffix, for prefilling the editor TextField.
    static func gramsLabelPlain(milligrams: Int64) -> String {
        let s = gramsLabel(milligrams: milligrams)
        return s.replacingOccurrences(of: " \(gramUnit)", with: "")
    }

    private func anchorLabel(for metal: PreciousMetal) -> String {
        let name = metal.displayName(locale: locale)
        let mg = nisabSettings.milligrams(for: metal) ?? 0
        return "\(name) (\(Self.gramsLabel(milligrams: mg)))"
    }

    // NF-093: a calm, tappable "{metal} price set N days ago — update?" row, shown only when the
    // user-entered price for `metal` exists and `MetalPrice.isStale` is true. Tapping reopens the
    // metal's price-entry sheet. Pure presentation — the figure is never auto-invalidated or refetched.
    @ViewBuilder private func stalenessNudgeRow(for metal: PreciousMetal) -> some View {
        if let price = store.price(for: metal, currency: currency), price.isStale() {
            let days = price.daysSinceSet()
            let name = metal.displayName(locale: locale)
            Button {
                openPriceEntry(for: metal)
            } label: {
                HStack(spacing: ThemeTokens.spaceSM) {
                    Image(systemName: "clock.badge.exclamationmark")
                        .foregroundStyle(ThemeTokens.semanticWarning)
                    Text(price.stalenessNudge(locale: locale)
                        ?? "\(name) price set \(days) days ago — update?")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                        .multilineTextAlignment(.leading)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .tint(ThemeTokens.brand)
            .accessibilityHint(Text("Reopens the \(name) price entry"))
        }
    }

    // MARK: - Nisab & hawl

    @ViewBuilder private var nisabHawlSection: some View {
        Section {
            if let start = store.hawlStart {
                let days = hawl.daysUntilDue(start: start)
                let due = hawl.dueDate(start: start)
                HStack {
                    Text("Hawl due in")
                    Spacer()
                    // Single localized format with the count arg so plural/RTL rules apply
                    // (Arabic has 6 plural forms; concatenating a Western digit with a separately
                    // localized "days" defeated inflection and misordered the number under RTL).
                    Text(days == 0 ? String(localized: "Due now") : String(localized: "\(days) days"))
                        .foregroundStyle(days == 0 ? ThemeTokens.brand : ThemeTokens.textSecondary)
                }
                HStack {
                    Text("Due date")
                    Spacer()
                    Text(DisplayDate.abbreviated(due, preference: .islamicUmmAlQura, locale: locale))
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                if days == 0 {
                    Button("Mark paid, start next year") { store.rollHawlForward() }
                        .tint(ThemeTokens.brand)
                }
                Button("Reset hawl clock", role: .destructive) { store.resetHawl() }
            } else {
                Text("Start the hawl clock when your wealth first passes the nisab. Zakat falls due one lunar year later.")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
                Button("Start hawl clock") { store.startHawl() }
                    .tint(ThemeTokens.brand)
            }
        } header: {
            Text("Hawl (lunar year)")
        }
    }

    // MARK: - Charity quick summary

    @ViewBuilder private var charitySection: some View {
        Section {
            let summaries = sadaqahService.summaries(entries: store.sadaqah)
                .filter { $0.currency == currency }
            if summaries.isEmpty {
                Text("No charity logged yet.")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                ForEach(summaries) { s in
                    HStack {
                        Text(s.kind.displayName(locale: locale))
                        Spacer()
                        CurrencyAmount(s.total, symbolHeight: 15)
                            .foregroundStyle(ThemeTokens.selectedCredit)
                    }
                }
            }
            // FEAT-151: log a donation — the sadaqah engine (store.addSadaqah) existed with no entry UI.
            Button {
                showLogDonation = true
            } label: {
                Label("Log a donation", systemImage: "plus.circle")
            }
            .tint(ThemeTokens.brand)
            // NF-079: full giving report (annual trend, zakat vs voluntary split, top recipients,
            // %-of-income). Free, deterministic; shares this screen's store and currency.
            NavigationLink {
                GivingReportView(store: store, currency: currency)
            } label: {
                Label("View giving report", systemImage: "chart.bar.doc.horizontal")
            }
            .tint(ThemeTokens.brand)
        } header: {
            Text("Sadaqah & zakat paid")
        }
    }

    @ViewBuilder private func amountRow(titleKey: LocalizedStringKey, money: Money) -> some View {
        PlanningValueRow {
            Text(titleKey)
        } value: {
            CurrencyAmount(money, symbolHeight: 15)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }
}

// MARK: - Manual metal-price entry (offline, optional)

/// A minimal sheet to enter the current per-gram price of a metal in a currency. Stored locally; the
/// app never fetches a price online. Uses a fixed-point decimal string parsed via `Money.parse` so the
/// 3-decimal OMR scale is honored and no `Double` enters the model.
struct MetalPriceEntryView: View {
    @ObservedObject var store: IslamicFinanceStore
    let metal: PreciousMetal
    let currency: Currency

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var text: String = ""
    @State private var invalid = false

    /// S11: whether a price already exists for this metal+currency, so the form reads as an "update"
    /// rather than a first-time "set". Drives the prefill and the nav title.
    private var existingPrice: MetalPrice? { store.price(for: metal, currency: currency) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("Price per gram")
                        Spacer()
                        TextField("0", text: $text)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    if invalid {
                        Text("Enter a valid amount (up to \(currency.minorUnitScale) decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                } header: {
                    Text("\(metal.displayName(locale: locale)) price")
                } footer: {
                    Text("Manual entry — read today's price from your preferred source. Nothing leaves your device.")
                }
            }
            .navigationTitle(existingPrice == nil ? Text("Set price") : Text("Update price"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
            }
            .keyboardDismissToolbar()
            // S11: prefill the field with the current figure on open so editing = updating, not retyping.
            // `decimalString` is the canonical ASCII form (e.g. "25.500") that round-trips via Money.parse.
            .onAppear {
                if text.isEmpty, let price = existingPrice {
                    text = price.perGram.decimalString
                }
            }
        }
    }

    private func save() {
        guard let parsed = try? Money.parse(text, currency: currency).money, parsed.amountMinor > 0 else {
            invalid = true
            return
        }
        guard store.setPrice(MetalPrice(metal: metal, pricePerGramMinor: parsed.amountMinor, currency: currency)) else { return }
        dismiss()
    }
}

// MARK: - S12: editable niṣāb weights

/// A sheet to edit the niṣāb weights in grams for gold and silver. Weights persist on-device via
/// `NisabSettingsStore`; defaults are the classical 85 g / 595 g. Grams are parsed to integer
/// milligrams (×1000) so no `Double` enters the threshold math. Offline, free, brand-green.
struct NisabWeightsEditorView: View {
    @ObservedObject var settings: NisabSettingsStore
    @Environment(\.dismiss) private var dismiss

    @State private var goldText: String = ""
    @State private var silverText: String = ""
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    weightRow(titleKey: "Gold nisab", text: $goldText)
                    weightRow(titleKey: "Silver nisab", text: $silverText)
                    if invalid {
                        Text("Enter a weight in grams greater than zero (up to 3 decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                } header: {
                    Text("Nisab weights (grams)")
                } footer: {
                    Text("The standard nisab is 85 g of gold or 595 g of silver. Change these only if you follow a different fiqh opinion. Nothing leaves your device.")
                }
                Section {
                    Button("Reset to standard (85 g / 595 g)") {
                        settings.reset()
                        load()
                    }
                    .tint(ThemeTokens.brand)
                }
            }
            .navigationTitle("Nisab weights")
            .onAppear(perform: load)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .keyboardDismissToolbar()
        }
    }

    @ViewBuilder private func weightRow(titleKey: LocalizedStringKey, text: Binding<String>) -> some View {
        HStack {
            Text(titleKey)
            Spacer()
            TextField("0", text: text)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
            Text("g").foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    private func load() {
        goldText = ZakatView.gramsLabelPlain(milligrams: settings.goldMilligrams)
        silverText = ZakatView.gramsLabelPlain(milligrams: settings.silverMilligrams)
    }

    private func save() {
        guard let g = Self.gramsToMilligrams(goldText), g > 0,
              let s = Self.gramsToMilligrams(silverText), s > 0 else { invalid = true; return }
        settings.setGoldMilligrams(g)
        settings.setSilverMilligrams(s)
        dismiss()
    }

    /// Parse a grams decimal string (e.g. "85", "87.5") to integer milligrams without `Double`.
    /// Accepts up to 3 fractional digits; returns nil on malformed input or > 3 decimals. Normalizes
    /// Eastern/Persian Arabic-Indic digits and the Arabic decimal mark to ASCII first, so a user typing
    /// native digits ("٨٥٫٥") on an Arabic .decimalPad parses identically to "85.5" (Arabic is a core
    /// market; matches Money.parse's ACC-06 digit-folding). Rejects a leading sign or a bad fraction
    /// rather than silently coercing it to a wrong weight.
    static func gramsToMilligrams(_ s: String) -> Int64? {
        var normalized = ""
        for scalar in s.trimmingCharacters(in: .whitespaces).unicodeScalars {
            switch scalar.value {
            case 0x0660...0x0669: normalized.unicodeScalars.append(UnicodeScalar(scalar.value - 0x0660 + 48)!)   // ٠–٩
            case 0x06F0...0x06F9: normalized.unicodeScalars.append(UnicodeScalar(scalar.value - 0x06F0 + 48)!)   // ۰–۹
            case 0x066B, 0x002C:  normalized.append(".")   // Arabic decimal mark / comma → "."
            default:              normalized.unicodeScalars.append(scalar)
            }
        }
        guard !normalized.isEmpty else { return nil }
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2,
              parts[0].isEmpty || parts[0].allSatisfy(\.isWholeNumber),   // reject a leading +/- or stray char
              let whole = Int64(parts[0].isEmpty ? "0" : String(parts[0])) else { return nil }
        var frac: Int64 = 0
        if parts.count == 2 {
            let fs = String(parts[1])
            guard !fs.isEmpty, fs.count <= 3, fs.allSatisfy(\.isWholeNumber),
                  let f = Int64((fs + "000").prefix(3)) else { return nil }
            frac = f
        }
        return whole * 1_000 + frac
    }
}

// MARK: - FEAT-151: log a charity donation

/// A minimal sheet to record a sadaqah/zakat payment. Amount is parsed via `Money.parse` (fixed-point,
/// honors OMR's 3-decimal scale, no `Double`). Free, on-device — mirrors `MetalPriceEntryView`.
struct SadaqahEntryFormView: View {
    @ObservedObject var store: IslamicFinanceStore
    let currency: Currency
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var kind: CharityKind = .sadaqah
    @State private var amountText = ""
    @State private var date = Date()
    @State private var recipient = ""
    @State private var note = ""
    @State private var invalid = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $kind) {
                        ForEach(CharityKind.allCases) { k in
                            Text(k.displayName(locale: locale)).tag(k)
                        }
                    }
                    HStack {
                        Text("Amount")
                        Spacer()
                        TextField("0", text: $amountText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                        Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                    }
                    DatePicker("Date", selection: $date, displayedComponents: .date)
                    if invalid {
                        Text("Enter a valid amount (up to \(currency.minorUnitScale) decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
                Section {
                    TextField("Recipient (optional)", text: $recipient)
                    TextField("Note (optional)", text: $note)
                } header: {
                    Text("Details")
                }
            }
            .navigationTitle(Text("Log a donation"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .keyboardDismissToolbar()
        }
    }

    private func save() {
        guard let parsed = try? Money.parse(amountText, currency: currency).money, parsed.amountMinor > 0 else {
            invalid = true; return
        }
        let r = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.addSadaqah(SadaqahEntry(
            kind: kind, amount: parsed, date: date,
            recipient: r.isEmpty ? nil : r,
            note: n.isEmpty ? nil : n
        )) else { return }
        dismiss()
    }
}

// MARK: - FEAT-152: manage precious-metal holdings

/// List + add/delete of the user's gold/silver holdings. Weight is entered in a chosen unit and stored
/// as integer milligrams (via MetalHolding's fixed-point init); purity is a karat picker. Free, offline.
struct MetalHoldingsView: View {
    @ObservedObject var store: IslamicFinanceStore
    let currency: Currency
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var showAdd = false

    var body: some View {
        NavigationStack {
            List {
                if store.metalHoldings.isEmpty {
                    Text("No holdings yet.")
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(store.metalHoldings) { h in holdingRow(h) }
                        .onDelete { idx in
                            idx.map { store.metalHoldings[$0] }.forEach(store.removeHolding)
                        }
                }
            }
            .muscatPage()
            .navigationTitle(Text("Gold & silver"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button { showAdd = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel(Text("Add holding"))
                }
            }
            .sheet(isPresented: $showAdd) { MetalHoldingEntryView(store: store) }
        }
    }

    @ViewBuilder private func holdingRow(_ h: MetalHolding) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            PlanningValueRow(icon: MuscatIcon(systemName: "seal", tone: h.metal == .gold ? .honey : .neutral)) {
                Text((h.label?.isEmpty == false) ? h.label! : h.metal.displayName(locale: locale))
                    .font(ThemeTokens.fontBodyMedium)
            } value: {
                Text(ZakatView.gramsLabel(milligrams: h.weightMilligrams))
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Text("\(h.metal.displayName(locale: locale)) · \(h.purityPerMille)‰\(h.isZakatable ? "" : " · non-zakatable")")
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }
}

/// Add-a-holding sheet: metal + weight + unit + karat/purity + optional label + zakatable toggle.
struct MetalHoldingEntryView: View {
    @ObservedObject var store: IslamicFinanceStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    @State private var metal: PreciousMetal = .gold
    @State private var weightText = ""
    @State private var unit: MetalWeightUnit = .gram
    @State private var purity: Int = 916   // 22-carat, a common Gulf-jewellery fineness
    @State private var label = ""
    @State private var isZakatable = true
    @State private var invalid = false

    // Common karat/purity choices; the associated value is purityPerMille (parts-per-thousand).
    private let purityChoices: [(label: String, perMille: Int)] = [
        ("24K (999)", 999), ("22K (916)", 916), ("21K (875)", 875), ("18K (750)", 750)
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Metal", selection: $metal) {
                        ForEach(PreciousMetal.allCases) { m in Text(m.displayName(locale: locale)).tag(m) }
                    }
                    HStack {
                        Text("Weight")
                        Spacer()
                        TextField("0", text: $weightText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                    Picker("Unit", selection: $unit) {
                        ForEach(MetalWeightUnit.allCases) { u in Text(u.displayName(locale: locale)).tag(u) }
                    }
                    Picker("Purity", selection: $purity) {
                        ForEach(purityChoices, id: \.label) { c in Text(c.label).tag(c.perMille) }
                    }
                    if invalid {
                        Text("Enter a valid weight (up to 3 decimals).")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                } footer: {
                    Text("24K is pure gold; 22K/21K/18K are common jewellery finenesses. Zakat counts the pure-metal weight, so lower-carat items are valued proportionally.")
                }
                Section {
                    TextField("Label (optional, e.g. Wedding set)", text: $label)
                    Toggle("Counts toward zakat", isOn: $isZakatable)
                }
            }
            .navigationTitle(Text("Add holding"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
            }
            .keyboardDismissToolbar()
        }
    }

    private func save() {
        // Reuse the shared fixed-point parser (thousandths-of-unit); MetalHolding's init converts to mg.
        guard let milliUnits = NisabWeightsEditorView.gramsToMilligrams(weightText), milliUnits > 0 else {
            invalid = true; return
        }
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard store.upsertHolding(MetalHolding(
            metal: metal,
            weightMilliUnits: milliUnits,
            unit: unit,
            purityPerMille: purity,
            label: trimmed.isEmpty ? nil : trimmed,
            isZakatable: isZakatable
        )) else { return }
        dismiss()
    }
}
