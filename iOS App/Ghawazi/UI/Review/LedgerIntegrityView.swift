// Local review of explicit non-settlement evidence in existing rows; no remote calls or automatic mutation.
import SwiftUI

struct LedgerIntegrityView: View {
    let repository: any TransactionRepository
    @State private var proposals: [LedgerIntegrityProposal] = []
    @State private var failed = false
    @State private var busy = false

    var body: some View {
        List {
            Section {
                Text(String(localized: "integrity.explanation", defaultValue: "Review declined attempts and bills issued without payment evidence. Confirming preserves the original record and removes it from settled balances and spending. It does not invent an attempted amount."))
                Text(String(localized: "integrity.identity", defaultValue: "Account identity, own transfers and possible duplicate receipts require your confirmation in the transaction editor. Similar amounts and dates do not establish the same event."))
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            if failed {
                Text(String(localized: "integrity.failed", defaultValue: "Couldn't read or save the correction. Your existing data is preserved. Please retry."))
            }
            ForEach(proposals) { proposal in
                Section {
                    Text(proposal.original.merchantName ?? String(localized: "integrity.unknown", defaultValue: "Unknown"))
                    Text(proposal.original.date, style: .date)
                    StatusPill(status: proposal.corrected.status)
                    // The imported amount may be a balance, not an attempted charge. Do not present it as fact.
                    Button(String(localized: "integrity.confirm", defaultValue: "Confirm settlement correction")) {
                        Task {
                            busy = true
                            defer { busy = false }
                            do {
                                try await LedgerIntegrityService(repository: repository).apply(proposal)
                                await load()
                            } catch { failed = true }
                        }
                    }.disabled(busy)
                }
            }
            if proposals.isEmpty && !failed {
                Text(String(localized: "integrity.empty", defaultValue: "No explicit settlement corrections found."))
            }
        }
        .muscatPage()
        .navigationTitle(String(localized: "integrity.title", defaultValue: "Review data integrity"))
        .task { await load() }
    }

    private func load() async {
        do {
            proposals = try await LedgerIntegrityService(repository: repository).settlementProposals()
            failed = false
        } catch { failed = true }
    }
}
