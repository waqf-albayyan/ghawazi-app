// Task 27 — debt-to-income ratio (Advanced). Sums the user's monthly debt obligations (minimum
// payments across unsettled liabilities in the selected currency) and divides by a user-entered
// monthly income. Pure ratio math in `DebtPlanner.debtToIncome`. Single currency (DTI across
// currencies is meaningless without FX). Advanced-only: gated by the caller.
import SwiftUI

struct DebtToIncomeView: View {
    private let monthlyDebt: Money
    private let currency: Currency

    @State private var incomeText: String = ""

    private let planner = DebtPlanner()

    init(liabilities: [Liability], currency: Currency = .omr) {
        self.currency = currency
        // Sum the recorded minimum payments for unsettled debts in this currency.
        // Only include a minimum payment when it is itself denominated in the selected
        // currency — never add raw minor units across currencies (there is no FX here).
        let total = liabilities
            .filter { !$0.isSettled && $0.remainingAmount.currency == currency }
            .reduce(Int64(0)) { sum, liability in
                guard let minimum = liability.minimumPayment, minimum.currency == currency else {
                    return sum
                }
                return sum + minimum.amountMinor
            }
        self.monthlyDebt = Money(amountMinor: total, currency: currency)
    }

    private var income: Money {
        (try? Money(decimalString: incomeText, currency: currency)) ?? .zero(in: currency)
    }

    private var dti: DebtPlanner.DebtToIncome {
        planner.debtToIncome(monthlyDebtPayments: monthlyDebt, monthlyIncome: income)
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("Monthly debt payments", value: monthlyDebt.displayString(showCode: true))
                HStack {
                    Text("Monthly income")
                    Spacer()
                    TextField("0", text: $incomeText)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .monospacedDigit()
                    Text(currency.code).foregroundStyle(ThemeTokens.textSecondary)
                }
            }

            if income.amountMinor > 0, let bps = dti.ratioBps {
                Section {
                    PlanningValueRow(icon: MuscatIcon(systemName: "chart.pie", tone: .iris)) {
                        Text("Debt-to-income").font(ThemeTokens.fontBodyMedium)
                    } value: {
                        Text(percentString(bps))
                            .font(ThemeTokens.fontTitle2)
                            .foregroundStyle(bandColor(dti.band))
                            .monospacedDigit()
                    }
                    if let band = dti.band {
                        Text(bandText(band))
                            .font(ThemeTokens.fontCaption)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                } footer: {
                    Text("Lenders generally consider 36% or below healthy; above 43% is high.")
                }
            }
        }
        .navigationTitle("Debt-to-Income")
        .keyboardDismissToolbar()
    }

    private func percentString(_ bps: Int) -> String {
        // Locale-aware percent so Arabic-Indic digits and localized percent sign are used.
        return (Double(bps) / 10000).formatted(.percent.precision(.fractionLength(2)))
    }

    private func bandColor(_ band: DebtPlanner.DebtToIncome.Band?) -> Color {
        switch band {
        case .healthy: return ThemeTokens.selectedCredit
        case .caution: return ThemeTokens.warningText
        case .high, .none: return ThemeTokens.selectedDebit
        }
    }

    private func bandText(_ band: DebtPlanner.DebtToIncome.Band) -> String {
        switch band {
        case .healthy: return String(localized: "Healthy")
        case .caution: return String(localized: "Use caution")
        case .high:    return String(localized: "High")
        }
    }
}

#Preview("DTI") {
    NavigationStack {
        DebtToIncomeView(liabilities: SampleData.liabilities)
    }
}
