// F8 — read-only account overview: the account's current balance plus its recent activity, with editing
// behind an explicit "Edit" button (so a row tap no longer drops straight into the edit form). Balance is
// computed by the list and passed in; transactions are loaded for this account only. Offline-first.
import SwiftUI

struct AccountDetailView: View {
    let account: Account
    let balance: Money?
    let repository: any AccountRepository
    let transactionRepository: (any TransactionRepository)?
    let onChanged: () -> Void

    @State private var transactions: [Transaction] = []
    @State private var hasLoaded = false
    @State private var loadFailed = false
    @State private var editing = false

    /// S1/SH-027 — stealth-balance gate: the headline balance masks in lockstep with Home's hero card.
    /// Individual activity amounts stay visible, matching the main transaction list's stealth posture.
    @AppStorage(StealthGate.stealthDefaultsKey) private var stealthBalances = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    HStack(spacing: ThemeTokens.spaceSM) {
                        MuscatIcon(systemName: account.type.systemImage, tone: account.type.muscatTone)
                            .accessibilityHidden(true)
                        Text("Balance")
                            .font(ThemeTokens.fontBodyMedium)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                    if let balance {
                        CurrencyAmount(balance, hidden: stealthBalances, symbolHeight: 20)
                            .font(ThemeTokens.fontTitle2)
                            .foregroundStyle(balance.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                            .monospacedDigit()
                    } else {
                        Text(account.currency.code)
                            .font(ThemeTokens.fontTitle3)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    }
                    Text(subtitle)
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                .padding(.vertical, ThemeTokens.spaceXS)
            }

            Section("Recent activity") {
                if loadFailed {
                    Text(String(localized: "accounts.activityFailed", defaultValue: "Couldn’t load recent activity."))
                    Button("Try again") { Task { await load() } }
                } else if !hasLoaded {
                    ProgressView()
                } else if transactions.isEmpty {
                    Text("No transactions on this account yet.")
                        .font(ThemeTokens.fontCallout)
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(transactions) { tx in
                        activityRow(tx)
                    }
                }
            }
        }
        .muscatPage()
        .listStyle(.insetGrouped)
        .navigationTitle(account.localizedDisplayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { editing = true }
            }
        }
        .sheet(isPresented: $editing) {
            AccountEditView(repository: repository, account: account) { _ in
                onChanged()
            }
        }
        .task { await load() }
    }

    private func activityRow(_ tx: Transaction) -> some View {
        AccountAmountRow {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(tx.merchantName ?? String(localized: "Transaction"))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if tx.status.affectsBalance && tx.amount.currency != account.currency {
                    Text(String(localized: "posting.needsReview", defaultValue: "Not included in balances. Check the account and statement amount."))
                        .font(ThemeTokens.fontCaption)
                } else {
                    StatusPill(status: tx.status)
                }
                Text(tx.date.formatted(date: .abbreviated, time: .omitted))
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        } amount: {
            Text(tx.displayAmountString(showCode: tx.amount.currency != account.currency))
                .font(ThemeTokens.fontBodyMedium)
                .foregroundStyle(!tx.status.affectsBalance || tx.direction == .transfer ? ThemeTokens.textSecondary
                                 : (tx.direction == .debit ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit))
                .monospacedDigit()
        }
        .listRowDensity()
    }

    private var subtitle: String {
        if let bank = account.bankName, !bank.isEmpty {
            return "\(bank) · \(account.type.displayName)"
        }
        return account.type.displayName
    }

    private func load() async {
        guard let transactionRepository else { loadFailed = true; return }
        // Newest-first, capped at 20: the store sorts by date desc (tie-broken by createdAt) and
        // honors `limit`, so "Recent activity" shows the 20 most recent rows rather than an
        // arbitrary 20 sliced off an unspecified order.
        let query = TransactionQuery(accountId: account.id, limit: 20)
        loadFailed = false
        hasLoaded = false
        do {
            let rows = try await transactionRepository.fetch(query: query)
            guard !Task.isCancelled else { return }
            transactions = rows
            hasLoaded = true
        } catch {
            guard !Task.isCancelled else { return }
            transactions = []
            loadFailed = true
        }
    }
}
