// F17 — set up the user's salary/income: the monthly amount, when it lands (payday), and an optional
// safety buffer. Saved on-device via `SalaryStore`. Setting a payday here also updates the shared payday
// anchor (`FeatureFlags.paydayOfMonth`) so pay-cycle reports and budgets line up. Deterministic, offline,
// integer-minor money — no FX, no AI.
import SwiftUI

struct SalarySetupView: View {
    @ObservedObject var store: SalaryStore
    @ObservedObject var featureFlags: FeatureFlags
    @Environment(\.dismiss) private var dismiss

    @State private var amountText: String
    @State private var currency: Currency
    @State private var payday: Int
    @State private var useBuffer: Bool
    // M-09: percent values are DECIMAL (Double) so a fractional-bps profile survives the editor
    // round-trip. The old Int fields floored 250 bps to "2" on open and saved it back as 200 bps —
    // silently changing a 2.5% buffer to 2% (and with it `plannableMinor` + every %-of-income budget).
    @State private var bufferPercent: Double
    @State private var useTax: Bool
    @State private var taxPercent: Double
    @State private var errorMessage: String?

    init(store: SalaryStore, featureFlags: FeatureFlags) {
        self.store = store
        self.featureFlags = featureFlags
        let existing = store.profile
        _amountText = State(initialValue: existing.map { Self.majorString($0.amount) } ?? "")
        _currency = State(initialValue: existing?.currency ?? .omr)
        _payday = State(initialValue: existing?.payday ?? featureFlags.payday ?? 25)
        _useBuffer = State(initialValue: (existing?.bufferBps ?? 0) > 0)
        _bufferPercent = State(initialValue: Double(existing?.bufferBps ?? 0) / 100)   // M-09: exact bps → %
        // S17: the simple form exposes the flat tax rate; a persisted progressive-bracket profile shows
        // tax "on" and is preserved on save (the flat stepper seeds from the rate, 0 if bracket-only).
        _useTax = State(initialValue: ((existing?.taxRateBps ?? 0) > 0) || !((existing?.taxBrackets ?? []).isEmpty))
        _taxPercent = State(initialValue: Double(existing?.taxRateBps ?? 0) / 100)     // M-09: exact bps → %
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField(currency.code, text: $amountText)
                        .keyboardType(.decimalPad)
                        .numericFieldAlignment()                   // A3/S14: digits stay visible in RTL
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Picker("Currency", selection: $currency) {
                        ForEach(Currency.selectable, id: \.code) { c in
                            Text(c.code).tag(c)
                        }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
                    // UI3-19: the amount text is re-parsed by build() at the selected currency's scale.
                    // On a currency switch, re-express the same numeric value in the new scale so the
                    // displayed text and the stored magnitude always agree (500.000 OMR -> 500.00 USD),
                    // instead of "500.000" being reinterpreted/rejected under a 2-decimal currency.
                    .onChange(of: currency) { oldCurrency, newCurrency in
                        amountText = Self.rescaledText(amountText, from: oldCurrency, to: newCurrency)
                    }
                }
            } header: {
                Text("Monthly income")
            } footer: {
                Text("Your usual gross pay each month, before income tax. Used to plan budgets and your pay cycle. Stays on this device.")
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            }

            Section {
                Picker("Payday", selection: $payday) {
                    ForEach(1...31, id: \.self) { day in
                        // S9: 29–31 are now selectable; 31 reads as "Last day of month" and resolves to the
                        // actual last day in short months at the pay-cycle computation.
                        Text(day == 31 ? String(localized: "Last day of month") : Self.ordinalDay(day)).tag(day)
                    }
                }
            } header: {
                Text("Payday")
            } footer: {
                Text("The day of the month your salary lands. Anchors pay-cycle spending and budgets.")
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            }

            Section {
                Toggle("Deduct income tax", isOn: $useTax.animation())
                if useTax {
                    // M-09: Double stepper (step 1) keeps a fractional persisted rate (e.g. 2.5%) intact;
                    // locale-aware formatting renders at most 2 fraction digits (bps precision). New key —
                    // the old auto-key "Tax rate: %lld%%" was Int-shaped and can't carry a decimal rate.
                    Stepper(value: $taxPercent, in: 0...60, step: 1) {
                        Text(String(format: String(localized: "salary.setup.taxRate", defaultValue: "Tax rate: %@%%"),
                                    taxPercent.formatted(.number.precision(.fractionLength(0...2)))))
                    }
                }
                if let net = netTakeHomePreview {
                    HStack {
                        Text("Net take-home")
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textPrimary)
                        Spacer()
                        Text(net.displayString())
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textPrimary)
                    }
                    // A11Y: a plain HStack row (no Button/NavigationLink to auto-combine it) would
                    // otherwise read as two separate VoiceOver stops -- the label, then the amount.
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text("Income tax")
            } footer: {
                Text("Optional. Your gross salary minus income tax is your net take-home. Used to plan budgets. Deducted before any buffer.")
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            }

            Section {
                Toggle("Plan with a buffer", isOn: $useBuffer.animation())
                if useBuffer {
                    // M-09: Double stepper — see the tax stepper above.
                    Stepper(value: $bufferPercent, in: 1...50, step: 1) {
                        Text(String(format: String(localized: "salary.setup.bufferRate", defaultValue: "Buffer: %@%%"),
                                    bufferPercent.formatted(.number.precision(.fractionLength(0...2)))))
                    }
                }
            } footer: {
                Text("Optional. Plan against a little less than you earn (e.g. 10%) to leave a cushion.")
                    .font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            }

            if store.hasProfile {
                Section {
                    Button(role: .destructive) {
                        guard store.clear() else { return }
                        dismiss()
                    } label: {
                        Text("Remove salary")
                    }
                }
            }

            if let errorMessage {
                Text(errorMessage).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticDebit)
            }
        }
        .navigationTitle("Income & salary")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save", action: save).disabled(!isValid)
            }
        }
        .keyboardDismissToolbar()
    }

    private var isValid: Bool { build() != nil }

    /// S17 — live net take-home for the tax section: gross (parsed) minus the chosen tax. nil until the
    /// amount parses, so the row only appears once there is a real figure to show.
    private var netTakeHomePreview: Money? {
        build()?.netTakeHome
    }

    private func save() {
        guard let profile = build() else {
            errorMessage = String(localized: "Enter a valid amount greater than zero.")
            return
        }
        guard store.save(profile) else { return }
        // Keep the shared payday anchor in sync so pay-cycle reports/budgets agree with the salary.
        featureFlags.paydayOfMonth = profile.payday
        dismiss()
    }

    private func build() -> SalaryProfile? {
        guard let amount = try? Money(decimalString: amountText, currency: currency), amount.amountMinor > 0 else { return nil }
        // S17: preserve an existing progressive-bracket configuration while tax stays on; otherwise the
        // simple form drives the flat rate. Turning tax off clears both.
        let existingBrackets = store.profile?.taxBrackets
        let keepBrackets = useTax ? (existingBrackets?.isEmpty == false ? existingBrackets : nil) : nil
        // M-09: percent → bps via rounding (not truncation) so 2.5% saves as exactly 250 bps.
        let flatRate: Int? = (useTax && keepBrackets == nil && taxPercent > 0) ? Int((taxPercent * 100).rounded()) : nil
        return SalaryProfile(
            id: store.profile?.id ?? UUID(),
            amountMinor: amount.amountMinor,
            currency: currency,
            payday: payday,
            bufferBps: useBuffer ? Int((bufferPercent * 100).rounded()) : nil,
            taxRateBps: flatRate,
            taxBrackets: keepBrackets,
            createdAt: store.profile?.createdAt ?? Date()
        )
    }

    // PERF-087: cache the ordinal formatter once instead of allocating a NumberFormatter on every
    // Payday row (ForEach(1...31)) each time `body` re-evaluates. Configuration never changes after init.
    private static let ordinalFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .ordinal
        return f
    }()

    private static func ordinalDay(_ day: Int) -> String {
        return ordinalFormatter.string(from: NSNumber(value: day)) ?? "\(day)"
    }

    /// UI3-19 — re-express `text` (a decimal amount valid for `from`) in `to`'s minor-unit scale.
    /// Preserves the numeric value the user typed by re-scaling exact minor units (HALF_UP, once).
    /// Returns the text unchanged when it can't be parsed under the old currency (e.g. mid-edit /
    /// empty), so switching currency never silently discards in-progress input.
    private static func rescaledText(_ text: String, from: Currency, to: Currency) -> String {
        guard from != to, let money = try? Money(decimalString: text, currency: from) else { return text }
        let fromFactor = from.minorUnitsPerMajor
        let toFactor = to.minorUnitsPerMajor
        guard fromFactor > 0, toFactor > 0 else { return text }
        // newMinor = oldMinor * toFactor / fromFactor, rounded HALF_UP exactly once via Decimal.
        let scaled = (Decimal(money.amountMinor) * Decimal(toFactor)) / Decimal(fromFactor)
        var rounded = Decimal()
        var source = scaled
        NSDecimalRound(&rounded, &source, 0, .plain) // .plain == HALF_UP for non-negative; symmetric otherwise
        let newMinor = NSDecimalNumber(decimal: rounded).int64Value
        return Money(amountMinor: newMinor, currency: to).decimalString
    }

    private static func majorString(_ money: Money) -> String {
        // UI3-20: delegate to Money.decimalString, which pads the minor part and
        // preserves the sign even for sub-major negatives (e.g. -0.500 → "-0.500").
        money.decimalString
    }
}
