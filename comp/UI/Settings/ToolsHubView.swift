// [comp pilot] merge target: iOS App/Ghawazi/UI/Tools/ToolsHubView.swift — scaffold
//
// Part A — the FEATURE launchers that were buried in Settings' "More" section are lifted OUT of Settings
// into their own calm hub. Settings is now only settings (see SettingsHubView.swift, 8 grouped rows);
// the "things you open and do" live here, one tap from a Tools entry point (a Home tile or a tab — the
// entry-point wiring is a merge step; see integration_notes).
//
// ─────────────────────────────────────────────────────────────────────────────────────────────────
// OLD SettingsView section  →  NEW Tools hub
// ─────────────────────────────────────────────────────────────────────────────────────────────────
// "More" · Goals & savings                → Tools · Saving & giving
// "More" · Zakat & charity                → Tools · Saving & giving
// "More" · Budgets                        → Tools · Budget & income
// "More" · Upcoming & recurring           → Tools · Budget & income
// "More" · Income & salary                → Tools · Budget & income
// "More" · What I owe                     → Tools · Debts
// "More" · Payoff planner                 → Tools · Debts
// "More" · Statements & due dates         → Tools · Debts
// "More" · Debt-to-income (advanced)      → Tools · Debts
// "More" · Travel & FX                    → Tools · More tools
// "More" · Business & VAT                 → Tools · More tools
// "More" · Review queue                   → Tools · More tools
// ─────────────────────────────────────────────────────────────────────────────────────────────────
//
// UI-O — "What I owe" (Debts) and "Upcoming & recurring" (Budget & income) are now ALSO promoted as
// Home tiles (HomeView.owedCard / .upcomingCard). This is a shortcut, not a relocation: both rows below
// stay put (mirrors how the reviewQueue tile already coexists with its own Review section), and each
// section now carries a footer naming the tile so meeting the same feature twice reads as intentional.
//
import SwiftUI

/// The Tools hub — feature launchers grouped into four calm sections. Takes the same `accounts` +
/// `categories` the data screens thread through; everything else comes from `AppEnvironment`.
struct ToolsHubView: View {
    @EnvironmentObject private var env: AppEnvironment
    let accounts: [Account]
    let categories: [Category]

    var body: some View {
        ToolsSession(lock: env.appLock, demo: env.demoMode, accounts: accounts, categories: categories)
    }
}

/// The parent withholds Tools in decoy. Tear down the entire navigation stack, including
/// any editor, cached store, or file exporter, on lock and session changes.
private struct ToolsSession: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var lock: AppLockService
    @ObservedObject var demo: DemoModeController
    @AppStorage(HomeViewModel.balanceHiddenDefaultsKey) private var hidden = false
    let accounts: [Account]
    let categories: [Category]

    var body: some View {
        if !lock.isLocked && !demo.isActive && !env.recoveryBlocked {
            ToolsList(accounts: accounts, categories: categories)
                .id(hidden)
        }
    }
}

private struct ToolsList: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var featureFlags: FeatureFlags
    let accounts: [Account]
    let categories: [Category]

    // ST-03 — advanced-mode power-user stores. `@StateObject` (not a fresh instance per render) so edits
    // persist for as long as the Tools hub stays on screen, matching `CaptureAutomationGroupView`'s
    // `customTemplateStore` pattern. Each store already persists its own data (UserDefaults-backed); these
    // screens existed and were fully built but had zero navigation entry point anywhere in the app.
    @StateObject private var smartFilterStore = SmartFilterStore()
    @StateObject private var learnedRuleStore = LearnedRuleStore()
    @StateObject private var fieldMappingPresetStore = FieldMappingPresetStore()
    @StateObject private var merchantDirectionOverrideStore = MerchantDirectionOverrideStore()
    @StateObject private var confidenceThresholdStore = ConfidenceThresholdStore()
    /// J1-06 — backs the "Recently Deleted" row below. Constructed the SAME way
    /// `TransactionListView` builds its own instance (no-arg — `.standard` UserDefaults, 30-day
    /// retention) so both surfaces read/write the identical on-device bin.
    @StateObject private var recentlyDeletedStore = RecentlyDeletedStore()

    var body: some View {
        NavigationStack {
            Form {
                // — Review queue — ST-03/U-03: moved to the TOP section (was buried in "More tools",
                // invisible whenever the count was 0 and otherwise easy to miss). This is the one item in
                // the hub a user is actively likely to need to act on, so it leads.
                Section(String(localized: "tools.section.review", defaultValue: "Review", comment: "Header for the top Tools-hub section containing the review queue")) {
                    // merge-dep: ReviewQueueView (iOS App/Ghawazi/UI/Review/ReviewQueueView.swift)
                    // U-03/JI-24: `IngestionComposition.skippedDuplicates` (App/Intents/ForwardMessageIntent.swift)
                    // is now the concrete `SkippedDuplicateProviding` conformer that backs the "recently
                    // skipped as duplicate" strip and its "Keep it" reinstate action.
                    NavigationLink {
                        // LP-5 — staged partial parses (design decision A) + the account-mapping link
                        // for a missing-institution partial.
                        ReviewQueueView(
                            repository: env.repository,
                            accounts: accounts,
                            categories: categories,
                            skippedDuplicates: IngestionComposition.skippedDuplicates,
                            pendingParseProvider: IngestionComposition.pendingParses,
                            accountMapper: IngestionComposition.sharedMapper
                        )
                    } label: {
                        MuscatHubRow(icon: "tray.full", tone: .honey, title: String(localized: "Review queue"))
                    }
                    // J1-06 — the browsable Recently-Deleted bin had no navigation entry point anywhere
                    // in the app. Mounted here, under Review, using the SAME construction pattern
                    // `TransactionListView` uses for its own `RecentlyDeletedStore` (no-arg: `.standard`
                    // UserDefaults, 30-day retention) so both surfaces share one bin.
                    NavigationLink {
                        RecentlyDeletedView(repository: env.repository, store: recentlyDeletedStore)
                    } label: {
                        MuscatHubRow(icon: "trash", tone: .neutral, title: String(localized: "recentlyDeleted.title", defaultValue: "Recently Deleted"))
                    }
                }

                // — Saving & giving —
                Section(String(localized: "tools.section.savingGiving", defaultValue: "Saving & giving")) {
                    // merge-dep: GoalsView (iOS App/Ghawazi/UI/Goals/GoalsView.swift)
                    NavigationLink {
                        GoalsView(store: env.goalStore, repository: env.repository)
                    } label: {
                        MuscatHubRow(icon: "target", tone: .mint, title: String(localized: "Goals & savings"))
                    }
                    // merge-dep: ZakatView (iOS App/Ghawazi/UI/Islamic/ZakatView.swift)
                    // CE-1: routed through `ZakatLoaderView`, which distinguishes a genuine balance-fetch
                    // failure from "no accounts/transactions yet" instead of silently computing the zakat
                    // cash base from an empty `[]` and presenting it as authoritative.
                    NavigationLink {
                        ZakatLoaderView()
                    } label: {
                        MuscatHubRow(icon: "hands.sparkles", tone: .mint, title: String(localized: "Zakat & charity"))
                    }
                }

                // — Budget & income — UI-O: "Upcoming & recurring" (below) is now ALSO a Home tile — a
                // shortcut, not a relocation, so the row stays here too (mirrors how the reviewQueue tile
                // already coexists with its own Review section above). The footer names the tile so a user
                // who meets it in both places isn't confused about the duplication.
                Section {
                    // merge-dep: BudgetListView (iOS App/Ghawazi/UI/Budgets/BudgetListView.swift)
                    NavigationLink {
                        BudgetListView(store: env.budgetStore, repository: env.repository,
                                       categories: categories, payday: env.featureFlags.payday)
                    } label: {
                        MuscatHubRow(icon: "chart.pie", tone: .mint, title: String(localized: "Budgets"))
                    }
                    NavigationLink {
                        RecurringEnvelopeListView(store: env.recurringEnvelopeStore,
                                                  repository: env.repository, categories: categories)
                    } label: {
                        MuscatHubRow(icon: "tray.2", tone: .honey, title: String(localized: "Spending envelopes"),
                                    subtitle: String(localized: "tools.envelopes.subtitle", defaultValue: "Free — a simple cap per category"))
                    }
                    // merge-dep: RecurringListView (iOS App/Ghawazi/UI/Recurring/RecurringListView.swift)
                    NavigationLink {
                        RecurringListView(store: env.recurringStore)
                    } label: {
                        MuscatHubRow(icon: "calendar.badge.clock", tone: .sky, title: String(localized: "Upcoming & recurring"),
                                    subtitle: String(localized: "tools.recurring.subtitle", defaultValue: "Manage your bills and their due dates"))
                    }
                    // Feature #9 — Subscriptions surface (read-only, driven by the same recurring items).
                    NavigationLink {
                        SubscriptionsView(items: env.recurringStore.items)
                    } label: {
                        MuscatHubRow(icon: "repeat", tone: .iris, title: String(localized: "Subscriptions"),
                                    subtitle: String(localized: "tools.subscriptions.subtitle", defaultValue: "Your spend summary for recurring bills"))
                    }
                    // merge-dep: SalarySetupView (iOS App/Ghawazi/UI/Settings/SalarySetupView.swift)
                    NavigationLink {
                        SalarySetupView(store: env.salaryStore, featureFlags: env.featureFlags)
                    } label: {
                        MuscatHubRow(icon: "banknote", tone: .mint, title: String(localized: "Income & salary"))
                    }
                } header: {
                    Text(String(localized: "tools.section.budgetIncome", defaultValue: "Budget & income"))
                } footer: {
                    Text(String(localized: "tools.section.budgetIncome.footer",
                                defaultValue: "“Upcoming bills” also appears as a Home tile."))
                }

                // — Debts — UI-O: "What I owe" (below) is now ALSO a Home tile — a shortcut, not a
                // relocation, so the row stays here too. Footer names the tile for the same reason above.
                Section {
                    // merge-dep: LiabilityStoreListView (iOS App/Ghawazi/UI/Liabilities/LiabilityListView.swift)
                    NavigationLink {
                        LiabilityStoreListView(store: env.liabilityStore,
                                               repository: env.repository, accounts: accounts, categories: categories)
                    } label: {
                        MuscatHubRow(icon: "creditcard", tone: .iris, title: String(localized: "What I owe"))
                    }
                    // merge-dep: PayoffPlannerView (iOS App/Ghawazi/UI/Liabilities/PayoffPlannerView.swift)
                    NavigationLink {
                        PayoffPlannerView(liabilities: env.liabilityStore.liabilities)
                    } label: {
                        MuscatHubRow(icon: "chart.line.downtrend.xyaxis", tone: .iris, title: String(localized: "Payoff planner"))
                    }
                    // merge-dep: StatementTrackerView (iOS App/Ghawazi/UI/Liabilities/StatementTrackerView.swift)
                    NavigationLink {
                        StatementTrackerView(liabilities: env.liabilityStore.liabilities)
                    } label: {
                        MuscatHubRow(icon: "calendar", tone: .sky, title: String(localized: "Statements & due dates"))
                    }
                    if featureFlags.advancedMode {
                        // merge-dep: DebtToIncomeView (iOS App/Ghawazi/UI/Liabilities/DebtToIncomeView.swift)
                        NavigationLink {
                            DebtToIncomeView(liabilities: env.liabilityStore.liabilities)
                        } label: {
                            MuscatHubRow(icon: "percent", tone: .iris, title: String(localized: "Debt-to-income"))
                        }
                    }
                } header: {
                    Text(String(localized: "tools.section.debts", defaultValue: "Debts"))
                } footer: {
                    Text(String(localized: "tools.section.debts.footer",
                                defaultValue: "“What I owe” also appears as a Home tile."))
                }

                // — Advanced — ST-03: five fully-built power-user screens with ZERO nav entry point
                // anywhere in the app until now (SmartFiltersView, RuleManagerView, FieldMappingPresetsView,
                // MerchantDirectionOverridesView, ConfidenceThresholdsView). Gated behind `advancedMode`
                // (same toggle that already gates custom regex / advanced charts elsewhere) rather than
                // deleted, since the underlying stores/logic already work and are user-visible power
                // features per PROJECT_DESCRIPTION's "advanced mode" contract.
                if featureFlags.advancedMode {
                    Section(String(localized: "tools.section.advanced", defaultValue: "Advanced", comment: "Header for the advanced-mode-only Tools-hub section")) {
                        // merge-dep: SmartFiltersView (iOS App/Ghawazi/UI/Settings/SmartFiltersView.swift)
                        // ST-03: passes the REAL `categories`, not the view's `SampleData.categories` default.
                        NavigationLink {
                            SmartFiltersView(store: smartFilterStore, repository: env.repository, categories: categories)
                        } label: {
                            MuscatHubRow(icon: "line.3.horizontal.decrease.circle", tone: .iris, title: String(localized: "tools.advanced.smartFilters", defaultValue: "Smart filters", comment: "Tools-hub row that opens saved smart-filter views"))
                        }
                        // merge-dep: RuleManagerView (iOS App/Ghawazi/UI/Settings/RuleManagerView.swift)
                        NavigationLink {
                            RuleManagerView(store: learnedRuleStore, repository: env.repository, categories: categories)
                        } label: {
                            MuscatHubRow(icon: "wand.and.stars", tone: .iris, title: String(localized: "tools.advanced.learnedRules", defaultValue: "Learned rules", comment: "Tools-hub row that opens the learned merchant→category rules manager"))
                        }
                        // merge-dep: FieldMappingPresetsView (iOS App/Ghawazi/UI/Settings/FieldMappingPresetsView.swift)
                        NavigationLink {
                            FieldMappingPresetsView(store: fieldMappingPresetStore, repository: env.repository)
                        } label: {
                            MuscatHubRow(icon: "text.viewfinder", tone: .sky, title: String(localized: "tools.advanced.fieldMappingPresets", defaultValue: "Field-mapping presets", comment: "Tools-hub row that opens per-bank field-mapping presets"))
                        }
                        // merge-dep: MerchantDirectionOverridesView (iOS App/Ghawazi/UI/Settings/MerchantDirectionOverridesView.swift)
                        NavigationLink {
                            MerchantDirectionOverridesView(store: merchantDirectionOverrideStore, repository: env.repository)
                        } label: {
                            MuscatHubRow(icon: "arrow.left.arrow.right", tone: .mint, title: String(localized: "tools.advanced.merchantDirectionOverrides", defaultValue: "Merchant direction overrides", comment: "Tools-hub row that opens per-merchant debit/credit direction overrides"))
                        }
                        // UI-N: MerchantAliasMergeView (iOS App/Ghawazi/UI/Merchants/MerchantAliasMergeView.swift)
                        // had zero navigation entry point despite `MerchantAliasStore` (env.merchantAliasStore)
                        // already being live — messy Omani SMS merchant strings make merging a real need.
                        // Sits next to the direction-override row: both are per-merchant data corrections.
                        NavigationLink {
                            MerchantAliasMergeLoaderView()
                        } label: {
                            MuscatHubRow(icon: "arrow.triangle.merge", tone: .sky, title: String(localized: "Merge merchants"))
                        }
                        // merge-dep: ConfidenceThresholdsView (iOS App/Ghawazi/UI/Settings/ConfidenceThresholdsView.swift)
                        NavigationLink {
                            ConfidenceThresholdsView(store: confidenceThresholdStore)
                        } label: {
                            MuscatHubRow(icon: "slider.horizontal.below.rectangle", tone: .honey, title: String(localized: "tools.advanced.confidenceThresholds", defaultValue: "Confidence thresholds", comment: "Tools-hub row that opens the parser confidence-threshold tuning screen"))
                        }
                    }
                }

                // — More tools —
                Section(String(localized: "tools.section.more", defaultValue: "More tools")) {
                    // merge-dep: TravelView (iOS App/Ghawazi/UI/Travel/TravelView.swift)
                    NavigationLink {
                        TravelView()
                    } label: {
                        MuscatHubRow(icon: "airplane", tone: .sky, title: String(localized: "Travel & FX"))
                    }
                    // merge-dep: BusinessVATView (iOS App/Ghawazi/UI/Business/BusinessVATView.swift)
                    NavigationLink {
                        BusinessVATView(
                            repository: env.repository,
                            categories: categories,
                            defaultBusinessScopeOn: $featureFlags.defaultBusinessScopeOn,
                            vatRateBasisPoints: $featureFlags.vatRateBasisPoints
                        )
                    } label: {
                        MuscatHubRow(icon: "briefcase", tone: .honey, title: String(localized: "Business & VAT"))
                    }
                    // UI-N: ATMReconciliationView (iOS App/Ghawazi/UI/Merchants/ATMReconciliationView.swift)
                    // — Task 52, complete and polished (hero figure, over-accounted warning, on-device
                    // privacy footnote) but had zero navigation entry point. Cash-heavy Oman usage and the
                    // default ATM-withdrawal detection make this a genuinely differentiating feature.
                    NavigationLink {
                        ATMReconciliationLoaderView(categories: categories)
                    } label: {
                        MuscatHubRow(icon: "banknote.fill", tone: .mint, title: String(localized: "Cash reconciliation"))
                    }
                    // ST-03: AccountMappingView (iOS App/Ghawazi/UI/Accounts/AccountMappingView.swift) — the
                    // sender→account mapping screen had no Settings/Tools entry point; the pending prompt
                    // only ever appeared inline, one sender at a time. `IngestionComposition.sharedMapper`
                    // is the SAME mapper instance the live ingestion path already resolves senders through
                    // (per its own doc comment: "Backs the ingestion resolver and powers AccountMappingView").
                    // merge-dep: IngestionComposition.sharedMapper (App/Intents/ForwardMessageIntent.swift)
                    NavigationLink {
                        AccountMappingView(mapper: IngestionComposition.sharedMapper, accounts: accounts)
                    } label: {
                        MuscatHubRow(icon: "arrow.triangle.branch", tone: .sky, title: String(localized: "tools.accountMapping.title", defaultValue: "Map bank senders to accounts", comment: "Tools-hub row that opens the sender-to-account mapping screen"))
                    }
                    // EASE-025: PasteMessageView (free manual-capture ingestion path) had no entry point.
                    NavigationLink {
                        PasteMessageView(onCaptured: nil)
                    } label: {
                        MuscatHubRow(icon: "doc.on.clipboard", tone: .sky, title: String(localized: "Paste a message"),
                                    subtitle: String(localized: "Capture a bank SMS by pasting it"))
                    }
                    // EASE-027: the Sharing module (bill split, who-owes-me, sub-accounts, joint goals,
                    // household ledger) had no entry point anywhere. Reachable only via this decoy-withheld hub.
                    NavigationLink {
                        SharingHubView(store: env.sharingStore)
                    } label: {
                        MuscatHubRow(icon: "person.2", tone: .iris, title: String(localized: "Sharing & household"))
                    }
                }
            }
            .navigationTitle(String(localized: "tools.hub.title", defaultValue: "Tools"))
        }
    }
}

/// Read both tables and the balance anchors before computing the liquid cash base.
private struct ZakatLoaderView: View {
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[Currency: Money]>()
    @State private var attempt = 0

    var body: some View {
        Group {
            if let liquid = read.current {
                ZakatView(store: env.islamicFinanceStore, nisabSettings: env.nisabSettingsStore,
                          liquidByCurrency: liquid, currency: HomeCurrency.current())
            } else if read.phase == .loading {
                ProgressView()
            } else {
                LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
            }
        }
        .task(id: attempt) {
            await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty) {
                let accounts = try await env.accountRepository.fetchAll()
                let transactions = try await env.repository.fetchAll()
                let result = BalanceService().balance(
                    for: .combinedAll, accounts: accounts.filter { $0.type != .credit },
                    transactions: transactions, snapshots: try LedgerReadFiles.balanceSnapshots())
                return Dictionary(result.totals.map { ($0.currency, $0) }, uniquingKeysWith: { first, _ in first })
            }
        }
    }
}

private struct ATMReconciliationLoaderView: View {
    let categories: [Category]

    var body: some View {
        TransactionToolLoader(transform: { $0 }) { transactions in
            ATMReconciliationView(currency: HomeCurrency.current(), transactions: transactions,
                                  cashSpendCategoryId: categories.first {
                                      $0.nameEn.caseInsensitiveCompare("Cash") == .orderedSame
                                  }?.id)
        }
    }
}

private struct MerchantAliasMergeLoaderView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        TransactionToolLoader(transform: { MerchantInsights().buildIndex($0).keys }) { merchants in
            MerchantAliasMergeView(merchants: merchants, store: env.merchantAliasStore)
        }
    }
}

private struct TransactionToolLoader<Row, Content: View>: View {
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[Row]>()
    @State private var attempt = 0
    let transform: ([Transaction]) -> [Row]
    let content: ([Row]) -> Content

    var body: some View {
        Group {
            if let rows = read.current {
                content(rows)
            } else if read.phase == .loading {
                ProgressView()
            } else {
                LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
            }
        }
        .task(id: attempt) {
            await read.reload(scope: LedgerReadScope(environment: env), isEmpty: \.isEmpty) {
                transform(try await env.repository.fetchAll())
            }
        }
    }
}

/// Settings and Tools share row geometry, including the full-width Tools sheet button.
struct MuscatHubRow: View {
    let icon: String
    let tone: MuscatTone
    let title: String
    var subtitle: String? = nil

    var body: some View {
        HStack(spacing: ThemeTokens.spaceSM + ThemeTokens.spaceXS) {
            MuscatIcon(systemName: icon, tone: tone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(title)
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                if let subtitle {
                    Text(subtitle)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.vertical, ThemeTokens.spaceXS)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

#Preview {
    let env = AppEnvironment.preview()
    return ToolsHubView(accounts: SampleData.accounts, categories: SampleData.categories)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
}
