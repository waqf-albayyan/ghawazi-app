import SwiftUI

struct SharingHubView: View {
    @ObservedObject var store: SharingStore

    private let engine = SplitEngine()

    private var activeSubs: [SubAccount] { store.subAccounts.filter { !$0.isArchived } }
    private var activeJointGoals: [JointGoal] { store.jointGoals.filter { !$0.isArchived } }

    var body: some View {
        NavigationStack {
            List {
                whoOwesMeSummary

                Section(header: Text("Bill splitting")) {
                    NavigationLink {
                        BillSplitListView(store: store)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            MuscatIcon(systemName: "person.2.square.stack", tone: .sky).accessibilityHidden(true)
                            Text("Split a bill").font(ThemeTokens.fontBodyMedium)
                        }
                    }
                    NavigationLink {
                        WhoOwesMeView(store: store)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            MuscatIcon(systemName: "arrow.down.left", tone: .mint).accessibilityHidden(true)
                            Text("Who owes me").font(ThemeTokens.fontBodyMedium)
                        }
                    }
                }

                Section(header: Text("Allowances & pockets")) {
                    NavigationLink {
                        SubAccountsView(store: store)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            MuscatIcon(systemName: "figure.2.and.child.holdinghands", tone: .honey).accessibilityHidden(true)
                            Text("Allowance accounts").font(ThemeTokens.fontBodyMedium)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        JointGoalsView(store: store)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            MuscatIcon(systemName: "target", tone: .iris).accessibilityHidden(true)
                            Text("Joint goals").font(ThemeTokens.fontBodyMedium)
                        }
                    }
                    NavigationLink {
                        HouseholdLedgerView(store: store)
                    } label: {
                        HStack(spacing: ThemeTokens.spaceSM) {
                            MuscatIcon(systemName: "house", tone: .mint).accessibilityHidden(true)
                            Text("Household ledger").font(ThemeTokens.fontBodyMedium)
                        }
                    }
                } header: {
                    Text("Shared")
                } footer: {
                    Text("Joint goals and household ledgers are stored on this device.")
                }
            }
            .muscatPage()
            .opacity(store.failure == nil ? 1 : 0)
            .accessibilityHidden(store.failure != nil)
            .sharingFeedback(store)
            .navigationTitle("Household & sharing")
        }
        // A retry that read different data invalidates outstanding edit sheets.
        .id(store.reloadGeneration)
    }

    /// PERF-141 — distinct currencies sorted by code, keeping the first of each run of equals, without
    /// building an intermediate `Set`/`Array` on every render.
    private static func distinctSortedCurrencies(_ input: [Currency]) -> [Currency] {
        var out: [Currency] = []
        for currency in input.sorted(by: { $0.code < $1.code }) where out.last?.code != currency.code {
            out.append(currency)
        }
        return out
    }

    /// A one-line cross-currency summary of what people owe the user, so the hub leads with the answer.
    @ViewBuilder private var whoOwesMeSummary: some View {
        let balances = engine.netBalances(across: store.splits).filter { $0.owesMe }
        if !balances.isEmpty {
            // Distinct currencies, sorted by code, without the intermediate Set churn on every render.
            // Dedup lives in a helper because a `for`/`var` can't sit directly in a @ViewBuilder body.
            let currencies = Self.distinctSortedCurrencies(balances.map(\.currency))
            Section {
                ForEach(currencies, id: \.code) { currency in
                    PlanningValueRow {
                        Text("Owed to me").font(ThemeTokens.fontSubheadline)
                            .foregroundStyle(ThemeTokens.textSecondary)
                    } value: {
                        CurrencyAmount(engine.totalOwedToMe(across: store.splits, currency: currency),
                                       symbolHeight: 18)
                            .font(ThemeTokens.fontTitle3.weight(.semibold))
                            .foregroundStyle(ThemeTokens.selectedCredit)
                    }
                }
            }
        }
    }
}

#Preview {
    SharingHubView(store: SharingStore(defaults: UserDefaults(suiteName: "preview.sharing")!))
}
