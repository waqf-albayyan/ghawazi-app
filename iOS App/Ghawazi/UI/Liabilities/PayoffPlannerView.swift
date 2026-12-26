// Task 20 (payoff planner snowball/avalanche) + Task 21 (debt-free date card) + Task 28 (extra-payment
// impact, Advanced). A deterministic planner UI over the recorded liabilities.
//
// The math is entirely in `DebtPlanner` (pure, tested). This view just collects the monthly budget and
// strategy, renders the resulting focus order, the debt-free date, and — in Advanced mode — the
// extra-payment "what if". Single-currency: the planner is scoped to the currency the user picks (no
// implicit FX), defaulting to the currency most debts are in.
import SwiftUI

struct PayoffPlannerView: View {
    @EnvironmentObject private var featureFlags: FeatureFlags

    private let debts: [DebtAccount]
    private let currencies: [Currency]

    @State private var strategy: PayoffStrategy = .avalanche
    @State private var currency: Currency
    @State private var monthlyBudgetText: String = ""
    @State private var extraText: String = ""

    private let planner = DebtPlanner()

    init(liabilities: [Liability]) {
        let accounts = liabilities.compactMap(DebtAccount.init(liability:))
        self.debts = accounts
        // Distinct currencies present, sorted by code; default to the currency holding the most debt
        // by total remaining balance (where the money actually is), not the highest record count —
        // otherwise many tiny debts in one currency hide a single large debt in another.
        let byCurrency = Dictionary(grouping: accounts, by: { $0.currency.code })
        let sorted = byCurrency.keys.sorted()
        self.currencies = sorted.compactMap { code in accounts.first { $0.currency.code == code }?.currency }
        // Same currency within a group ⇒ same scale, so summing minor units is exact and comparable.
        let defaultCurrency = byCurrency.max {
            $0.value.reduce(Int64(0)) { $0 + $1.balance.amountMinor }
                < $1.value.reduce(Int64(0)) { $0 + $1.balance.amountMinor }
        }?.value.first?.currency ?? .omr
        _currency = State(initialValue: defaultCurrency)
    }

    private var monthlyBudget: Money {
        (try? Money(decimalString: monthlyBudgetText, currency: currency)) ?? .zero(in: currency)
    }

    private var extra: Money {
        (try? Money(decimalString: extraText, currency: currency)) ?? .zero(in: currency)
    }

    private var plan: PayoffPlan {
        planner.plan(debts: debts, strategy: strategy, monthlyBudget: monthlyBudget, currency: currency)
    }

    var body: some View {
        Form {
            if debts.isEmpty {
                Section { Text("No debts to plan — you owe nothing.") }
            } else {
                inputSection
                if monthlyBudget.amountMinor > 0 {
                    resultSection
                    if featureFlags.advancedMode {
                        extraPaymentSection
                    }
                }
            }
        }
        .navigationTitle("Payoff Planner")
        .keyboardDismissToolbar()
    }

    private var inputSection: some View {
        Section {
            Picker("Strategy", selection: $strategy) {
                Text("Avalanche").tag(PayoffStrategy.avalanche)
                Text("Snowball").tag(PayoffStrategy.snowball)
            }
            .pickerStyle(.segmented)

            if currencies.count > 1 {
                Picker("Currency", selection: $currency) {
                    ForEach(currencies, id: \.code) { c in Text(c.code).tag(c) }
                }
            }

            HStack {
                Text("Monthly budget")
                Spacer()
                TextField("0", text: $monthlyBudgetText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
            }
        } header: {
            Text("Plan")
        } footer: {
            Text(strategy == .avalanche
                 ? String(localized: "Avalanche pays the highest-rate debt first — the cheapest path.")
                 : String(localized: "Snowball pays the smallest balance first — for quick wins."))
        }
    }

    @ViewBuilder
    private var resultSection: some View {
        if !plan.isFeasible {
            Section {
                Label("Budget too low to make progress", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(ThemeTokens.warningText)
                Text("Increase your monthly budget so it covers at least the interest charged each month.")
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        } else {
            Section {
                DebtFreeDateCard(plan: plan)
            }
            Section {
                ForEach(Array(plan.order.enumerated()), id: \.element.id) { index, debt in
                    PlanningValueRow {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            Text("\(index + 1)").font(ThemeTokens.fontFootnote.weight(.semibold)).foregroundStyle(MuscatTone.iris.ink)
                                .padding(ThemeTokens.spaceSM)
                                .background(MuscatTone.iris.fill, in: Circle())
                            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                                Text(debt.name).font(ThemeTokens.fontBodyMedium)
                                if let cleared = plan.clearedMonthByDebt[debt.id] {
                                    Text(String(localized: "Cleared in month \(cleared)"))
                                        .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                                }
                            }
                        }
                    } value: {
                        // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                        CurrencyAmount(debt.balance, symbolHeight: 15).monospacedDigit()
                            .foregroundStyle(ThemeTokens.selectedDebit)
                    }
                }
            } header: {
                Text("Focus order")
            } footer: {
                Text(String(localized: "Total interest: \(plan.totalInterest.displayString(showCode: true))"))
            }
        }
    }

    @ViewBuilder
    private var extraPaymentSection: some View {
        Section {
            HStack {
                Text("Extra each month")
                Spacer()
                TextField("0", text: $extraText)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
            }
            if extra.amountMinor > 0 {
                let impact = planner.extraPaymentImpact(
                    debts: debts, strategy: strategy, monthlyBudget: monthlyBudget, extra: extra, currency: currency
                )
                if impact.bothFeasible {
                    LabeledContent("Interest saved", value: impact.interestSaved.displayString(showCode: true))
                    LabeledContent("Months saved", value: "\(impact.monthsSaved)")
                } else {
                    Text("Add a feasible budget to see the impact.")
                        .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        } header: {
            Text("Extra-payment impact")
        } footer: {
            Text("See how a recurring extra payment shortens the plan and cuts interest.")
        }
    }
}

/// Task 21 — the debt-free date headline card.
struct DebtFreeDateCard: View {
    let plan: PayoffPlan
    private let planner = DebtPlanner()

    var body: some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            HStack(spacing: ThemeTokens.spaceSM) {
                MuscatIcon(systemName: "calendar.badge.checkmark", tone: .mint).accessibilityHidden(true)
                Text("Debt-free date")
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            if let date = planner.debtFreeDate(for: plan) {
                Text(DisplayDate.abbreviated(date, preference: FeatureFlags.persistedCalendar()))
                    .font(ThemeTokens.fontTitle1)
                    .foregroundStyle(ThemeTokens.brand)
                Text(String(localized: "\(plan.months) months from now"))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                Text("—")
                    .font(ThemeTokens.fontTitle1)
                    .foregroundStyle(ThemeTokens.textPrimary)
            }
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }
}

#Preview("Planner") {
    NavigationStack {
        PayoffPlannerView(liabilities: SampleData.liabilities)
            .environmentObject(FeatureFlags())
    }
}
