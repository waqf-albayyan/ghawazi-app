// Task 22 (installment schedule) + Task 23 (amortization breakdown, Advanced) + Task 25
// (min-vs-full payment) + Task 26 (interest/profit paid-to-date) for a single liability.
//
// The schedule itself comes from `AmortizationCalculator` (flat installment when there's no APR,
// reducing-balance amortization when there is). The per-row interest/principal split is only shown in
// Advanced mode (task 23); the plain installment list (task 22) is always available. The
// min-vs-full comparison (task 25) is shown for revolving/rated debts.
import SwiftUI

struct InstallmentScheduleView: View {
    @EnvironmentObject private var featureFlags: FeatureFlags

    private let liability: Liability
    private let schedule: AmortizationSchedule
    private let debt: DebtAccount?

    private let planner = DebtPlanner()

    /// Build the schedule from the liability's recorded fields. A rated debt (APR present) amortizes
    /// over its remaining term; an interest-free installment uses a flat schedule.
    init(liability: Liability) {
        self.liability = liability
        self.debt = DebtAccount(liability: liability)
        self.schedule = Self.schedule(for: liability)
    }

    static func schedule(for liability: Liability) -> AmortizationSchedule {
        let amortizer = AmortizationCalculator()
        let months = liability.remainingInstallments ?? liability.termMonths ?? 12
        let calendar = ReportingService.reportCalendar
        let paid = max(0, (liability.termMonths ?? months) - months)
        let plan: AmortizationSchedule
        if let apr = liability.aprBps, apr > 0 {
            plan = amortizer.amortize(principal: liability.remainingAmount, months: months, aprBps: apr)
        } else if let count = liability.remainingInstallments, count > 0, let term = liability.termMonths {
            // Preserve the contractual amount of future installments. A part-payment
            // reduces the next installment only, without spreading it over all months.
            let original = amortizer.flatInstallment(total: liability.totalAmount, months: term)
            var outstanding = liability.remainingAmount.amountMinor
            let currency = liability.remainingAmount.currency
            let entries = original.entries.suffix(count).map { entry in
                let payment = Money(amountMinor: outstanding - entry.remainingBalance.amountMinor, currency: currency)
                outstanding = entry.remainingBalance.amountMinor
                return AmortizationEntry(number: entry.number, dueDate: nil, payment: payment,
                                         interest: .zero(in: currency), principal: payment,
                                         remainingBalance: entry.remainingBalance)
            }
            plan = AmortizationSchedule(currency: currency, entries: entries, totalPaid: liability.remainingAmount,
                                        totalInterest: .zero(in: currency), principal: liability.remainingAmount,
                                        monthlyPayment: original.monthlyPayment)
        } else {
            let profit = liability.totalRepayable.flatMap { repay -> Money? in
                guard repay.currency == liability.totalAmount.currency else { return nil }
                return Money(amountMinor: max(0, repay.amountMinor - liability.totalAmount.amountMinor),
                             currency: liability.totalAmount.currency)
            }
            plan = amortizer.flatInstallment(total: liability.totalRepayable ?? liability.remainingAmount,
                                             months: months, profit: profit)
        }
        // Anchor directly to the next due date. Subtracting a month first would
        // silently change March 31 to March 28 when February is shorter.
        let entries = plan.entries.map { entry in
            let due: Date?
            if let next = liability.dueDate {
                due = calendar.date(byAdding: .month, value: entry.number - paid - 1, to: next)
            } else {
                due = calendar.date(byAdding: .month, value: entry.number, to: liability.createdAt)
            }
            return AmortizationEntry(number: entry.number, dueDate: due, payment: entry.payment,
                                     interest: entry.interest, principal: entry.principal,
                                     remainingBalance: entry.remainingBalance)
        }
        return AmortizationSchedule(currency: plan.currency, entries: entries, totalPaid: plan.totalPaid,
                                    totalInterest: plan.totalInterest, principal: plan.principal,
                                    monthlyPayment: plan.monthlyPayment)
    }

    var body: some View {
        List {
            summarySection
            if liability.totalRepayable != nil {
                interestPaidSection
            }
            if let debt, debt.aprBps > 0 {
                minVsFullSection(debt: debt)
            }
            scheduleSection
        }
        .muscatPage()
        .listStyle(.insetGrouped)
        .navigationTitle(Text(verbatim: liability.name))
    }

    private func amountRow(_ title: LocalizedStringKey, _ amount: Money,
                           icon: MuscatIcon? = nil, color: Color = ThemeTokens.textPrimary) -> some View {
        PlanningValueRow(icon: icon) {
            Text(title).foregroundStyle(ThemeTokens.textPrimary)
        } value: {
            CurrencyAmount(amount, symbolHeight: 15)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    private func monthRow(_ title: LocalizedStringKey, _ months: Int) -> some View {
        PlanningValueRow {
            Text(title)
        } value: {
            Text(months, format: .number).monospacedDigit()
        }
        .foregroundStyle(ThemeTokens.textPrimary)
        .accessibilityElement(children: .combine)
    }

    private var summarySection: some View {
        Section {
            amountRow("Monthly payment", schedule.monthlyPayment,
                      icon: MuscatIcon(systemName: "calendar", tone: .sky))
            monthRow("Months", schedule.months)
            if schedule.totalInterest.amountMinor > 0 {
                amountRow("Total interest", schedule.totalInterest, color: ThemeTokens.selectedDebit)
            }
            amountRow("Total to pay", schedule.totalPaid)
        }
        .listRowBackground(ThemeTokens.surface)
    }

    /// Task 26 — interest/profit paid so far.
    @ViewBuilder
    private var interestPaidSection: some View {
        if let repay = liability.totalRepayable {
            let paid = planner.interestPaidToDate(
                totalRepayable: repay, financed: liability.totalAmount, remaining: liability.remainingAmount
            )
            Section {
                amountRow("Interest paid to date", paid, color: ThemeTokens.selectedDebit)
            } footer: {
                Text("The financing cost recognized so far, in step with the principal you've repaid.")
            }
            .listRowBackground(ThemeTokens.surface)
        }
    }

    /// Task 25 — minimum vs a full(er) payment.
    private func minVsFullSection(debt: DebtAccount) -> some View {
        let full = schedule.monthlyPayment
        let comparison = planner.compareMinimumVsFull(debt: debt, fullPayment: full)
        return Section {
            if comparison.minimumFeasible {
                monthRow("Minimum-only months", comparison.minimumMonths)
                amountRow("Minimum-only interest", comparison.minimumInterest)
                // The saving rows are only meaningful against a minimum that actually clears the debt.
                amountRow("Interest saved", comparison.interestSaved)
                monthRow("Months saved", comparison.monthsSaved)
            } else {
                // When the minimum never amortizes, the true saving is unbounded — showing "0" would be
                // misleading, so we explain the situation instead of the numeric rows.
                Text("Paying only the minimum never clears this debt — the full payment saves you the entire interest and an unlimited amount of time.")
                    .font(ThemeTokens.fontCaption).foregroundStyle(ThemeTokens.warningText)
            }
        } header: {
            Text("Minimum vs. full payment")
        }
        .listRowBackground(ThemeTokens.surface)
    }

    private var scheduleSection: some View {
        Section {
            ForEach(schedule.entries) { entry in
                installmentRow(entry)
            }
        } header: {
            Text("Schedule")
        }
        .listRowBackground(ThemeTokens.surface)
    }

    private func installmentRow(_ entry: AmortizationEntry) -> some View {
        VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
            PlanningValueRow {
                Text(String(localized: "Payment \(entry.number)"))
            } value: {
                CurrencyAmount(entry.payment, symbolHeight: 15)
            }
            .font(ThemeTokens.fontBodyMedium)
            .foregroundStyle(ThemeTokens.textPrimary)
            .accessibilityElement(children: .combine)
            Group {
                if let due = entry.dueDate {
                    Text(DisplayDate.abbreviated(due, preference: FeatureFlags.persistedCalendar()))
                }
                // Task 23 — interest/principal split only in Advanced mode.
                if featureFlags.advancedMode, entry.interest.amountMinor > 0 {
                    installmentDetail("Interest", entry.interest)
                    installmentDetail("Principal", entry.principal)
                }
                installmentDetail("Remaining", entry.remainingBalance)
            }
            .font(ThemeTokens.fontFootnote)
            .foregroundStyle(ThemeTokens.amountSecondary)
        }
        .listRowDensity()
    }

    private func installmentDetail(_ title: LocalizedStringKey, _ amount: Money) -> some View {
        PlanningValueRow {
            Text(title)
        } value: {
            CurrencyAmount(amount, symbolHeight: 12)
        }
        .accessibilityElement(children: .combine)
    }
}

#Preview("Installment") {
    NavigationStack {
        InstallmentScheduleView(liability: SampleData.liabilities[1])
            .environmentObject(FeatureFlags())
    }
}
