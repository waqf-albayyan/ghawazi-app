// NF-082 — reconciliation-gap drilldown: which days the computed running balance diverges from the
// bank-stated snapshot, and by how much, so the user can hunt the missed or duplicated message.
//
// When the ledger's running balance drifts from a bank-stated figure there is otherwise no view of *where*
// the chain broke. This investigative report replays the running balance over the account's transactions
// (via `BalanceLedger.reconciliationGaps`) and lists each divergent day with the computed vs stated figure
// and the signed gap, plus a plain-language hint at the likely cause (missed/duplicate debit vs credit).
//
// Deterministic, free, offline. Brand: flat deep-Omani-green, no gradients. Inputs are injected so the
// screen previews/tests without a store; the host computes the replay off the main actor.
import SwiftUI

struct ReconciliationReportView: View {
    let accountName: String
    let currency: Currency
    let gaps: [BalanceLedger.ReconciliationGap]

    var body: some View {
        List {
            if gaps.isEmpty {
                Section {
                    Label(String(localized: "No gaps found — the ledger matches every bank-stated balance."),
                          systemImage: "checkmark.seal")
                        .foregroundStyle(ThemeTokens.selectedCredit)
                }
            } else {
                Section {
                    ForEach(gaps) { gap in
                        gapRow(gap)
                    }
                } header: {
                    Text(String(localized: "Days that don't reconcile"))
                } footer: {
                    Text(String(localized: "A gap means a message is missing or counted twice on that day. Positive = ledger is ahead of the bank; negative = behind."))
                }
            }
        }
        .muscatPage()
        .navigationTitle(String(localized: "Reconciliation"))
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func gapRow(_ gap: BalanceLedger.ReconciliationGap) -> some View {
        let ahead = gap.differenceMinor > 0
        let magnitude = Money(amountMinor: Int64(clamping: gap.differenceMinor.magnitude), currency: currency)
        VStack(alignment: .leading, spacing: 6) {
            ReportAmountLine(money: magnitude, color: ThemeTokens.warningText, prefix: ahead ? "+" : "−") {
                Text(gap.date, style: .date)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
            }
            ReportAmountLine(money: gap.computed) { Text("Computed") }
            ReportAmountLine(money: gap.stated) { Text("Bank") }
            Text(hint(ahead: ahead))
                .font(ThemeTokens.fontFootnote)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
        .padding(.vertical, 2)
    }

    /// Plain-language likely cause for the gap's direction.
    private func hint(ahead: Bool) -> String {
        ahead
            ? String(localized: "Likely a missed debit or a double-counted credit around this date.")
            : String(localized: "Likely a missed credit or a double-counted debit around this date.")
    }
}
