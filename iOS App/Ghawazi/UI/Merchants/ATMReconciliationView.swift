// Task 52 UI — ATM cash reconciliation. Shows how much withdrawn cash is still unaccounted for, per
// currency, and lets the user see it reconcile as they log cash spending. Flat, brand-consistent surfaces.
import SwiftUI

struct ATMReconciliationView: View {
    let currency: Currency
    let transactions: [Transaction]
    /// The id of the user's "Cash" category, if one exists — debits tagged to it count as accounted-for.
    let cashSpendCategoryId: UUID?

    /// Recomputed from the current inputs on each access — deterministic and cheap (one linear scan),
    /// so there's no benefit to caching it in `@State`. Caching it there would go stale when this view
    /// is mounted before its `transactions` have finished loading (see the Tools-hub loader wrapper that
    /// constructs this view with `[]` first, then re-renders with the fetched set).
    private var result: CashReconciliation {
        ATMReconciliation().reconcile(
            currency: currency, transactions: transactions, cashSpendCategoryId: cashSpendCategoryId)
    }

    /// True when the user has logged MORE cash spending than they withdrew here (over-tagged Cash, or
    /// withdrawals sit in another account). `unaccounted` is floored at zero, so this is the only signal
    /// that distinguishes "over-accounted" from "exactly reconciled".
    private var isOverAccounted: Bool {
        result.accountedFor.amountMinor > result.withdrawn.amountMinor
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                    Text(String(localized: "Unaccounted cash"))
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                    CurrencyAmount(result.unaccounted, symbolHeight: 24)
                        .font(ThemeTokens.fontTitle1)
                        .foregroundStyle(result.isReconciled ? ThemeTokens.selectedCredit : ThemeTokens.textPrimary)
                    if isOverAccounted {
                        Label(String(localized: "More logged than withdrawn — check your Cash tags"), systemImage: "exclamationmark.triangle.fill")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    } else if result.isReconciled {
                        Label(String(localized: "All cash accounted for"), systemImage: "checkmark.seal.fill")
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.semanticCredit)
                    }
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            }

            Section(String(localized: "Breakdown")) {
                row(String(localized: "Withdrawn at ATMs"), result.withdrawn)
                row(String(localized: "Logged as cash spending"), result.accountedFor)
                LabeledContent(String(localized: "Withdrawals"), value: "\(result.withdrawalCount)")
            }

            Section {
                Text(String(localized: "Tag cash purchases to your Cash category to reconcile what you withdrew. Ghawazi never uploads any of this — it's calculated on your device."))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .muscatPage()
        .navigationTitle(String(localized: "Cash reconciliation"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ label: String, _ money: Money) -> some View {
        HStack {
            Text(label).foregroundStyle(ThemeTokens.textSecondary)
            Spacer()
            CurrencyAmount(money, symbolHeight: 14)
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(ThemeTokens.textPrimary)
        }
    }
}
