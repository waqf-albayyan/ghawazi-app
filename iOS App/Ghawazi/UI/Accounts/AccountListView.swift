// Lists the user's accounts and cards across banks; entry point for creating and editing them.
import SwiftUI

/// B4 — bundles read + record access to the persisted net-worth series (`NetWorthSeriesStore`) so
/// `AccountListViewModel` has a single "unavailable" state (`nil`) that cleanly skips BOTH reading and
/// writing. That matters for a decoy/duress session: it must not read the real net-worth history back
/// onto screen any more than it should write decoy-account data into the real series.
struct NetWorthSeriesAccess {
    let points: () throws -> [NetWorthPoint]
    let record: (NetWorthService.Snapshot, Date) -> Void

    static func live() -> NetWorthSeriesAccess {
        NetWorthSeriesAccess(
            points: {
                try AccountCompanions.file(NetWorthSeries.self, at: NetWorthSeriesStore.defaultFileURL)?.allPoints() ?? []
            },
            record: { snapshot, date in NetWorthSeriesStore.capture(snapshot, date: date) }
        )
    }
}

/// Loads accounts and exposes the few mutations the list performs (archive/unarchive, delete). The
/// data source and writes are injected as closures rather than a concrete repository so the screen
/// previews and tests without a SwiftData store; the app uses the `repository:` convenience init.
///
/// Active and archived accounts are split for the two-section list. `loadedById` retains the loaded
/// accounts so an archive toggle resolves an id back to the full value to mutate.
@MainActor
final class AccountListViewModel: ObservableObject {

    @Published private(set) var active: [Account] = []
    @Published private(set) var archived: [Account] = []
    @Published private(set) var hasLoaded = false
    /// F8 — current balance per account, computed from transactions + balance anchors. Empty when no
    /// transaction source is wired (previews/tests that only inject accounts).
    @Published private(set) var balancesById: [UUID: Money] = [:]
    /// B4 — the persisted net-worth trend, re-read after every `load()` so a just-recorded point shows
    /// immediately. Empty when `netWorthAccess` is `nil` (previews/tests, or a decoy/duress session).
    @Published private(set) var netWorthPoints: [NetWorthPoint] = []

    @Published private(set) var loadFailed = false
    @Published private(set) var isWriting = false
    @Published private(set) var unresolved: [Transaction] = []
    @Published var writeError: String?
    private var loadID = UUID()
    private var loadedById: [UUID: Account] = [:]
    private var archivedRows: [UUID: [Transaction]] = [:]
    private let fetchLedger: () async throws -> (accounts: [Account], rows: [Transaction])
    private let fetchSnapshots: () throws -> [BalanceSnapshot]
    private let fetchLiabilities: () throws -> [Liability]
    private let netWorthAccess: NetWorthSeriesAccess?
    private let applyUpdate: (Account, Account) async throws -> Void
    private let store: AccountStore?

    init(
        fetchAccounts: @escaping () async throws -> [Account],
        fetchTransactions: @escaping () async throws -> [Transaction] = { [] },
        fetchSnapshots: @escaping () throws -> [BalanceSnapshot] = { [] },
        fetchLiabilities: @escaping () throws -> [Liability] = { [] },
        netWorthAccess: NetWorthSeriesAccess? = nil,
        store: AccountStore? = nil,
        applyUpdate: @escaping (Account, Account) async throws -> Void = { _, _ in throw AccountStoreError.unavailable }
    ) {
        self.store = store
        self.fetchLedger = {
            if let store { return try await store.ledgerSnapshot() }
            return (try await fetchAccounts(), try await fetchTransactions())
        }
        self.fetchSnapshots = fetchSnapshots
        self.fetchLiabilities = fetchLiabilities
        self.netWorthAccess = netWorthAccess
        self.applyUpdate = applyUpdate
    }

    convenience init(
        repository: any AccountRepository,
        transactionRepository: (any TransactionRepository)? = nil,
        liabilityStore: LiabilityStore? = nil
    ) {
        // Only enable destructive writes for a real, shared ledger. Decoy repositories
        // must neither consult live companion stores nor fall back to non-atomic writes.
        let store: AccountStore?
        if let accounts = repository as? AccountStore, let rows = transactionRepository as? TransactionStore,
           accounts.modelContainer === rows.modelContainer {
            store = accounts
        } else { store = nil }
        self.init(
            fetchAccounts: { try await repository.fetchAll(includeArchived: true) },
            fetchTransactions: {
                guard let transactionRepository else { throw AccountStoreError.unavailable }
                return try await transactionRepository.fetchAll()
            },
            fetchSnapshots: { liabilityStore == nil ? [] : try AccountCompanions.snapshots() },
            fetchLiabilities: {
                guard let liabilityStore else { return [] }
                let saved = try AccountCompanions.values([Liability].self, key: LiabilityStore.storageKey) ?? []
                guard saved == liabilityStore.liabilities else { throw AccountStoreError.staleReview }
                return saved
            },
            netWorthAccess: liabilityStore != nil ? .live() : nil,
            store: store,
            applyUpdate: { account, expected in
                if let store { try await store.change(account, expected: expected) }
                else { try await repository.update(account) }
            }
        )
    }

    func load() async {
        let request = UUID()
        loadID = request
        do {
            let (accounts, transactions) = try await fetchLedger()
            guard request == loadID, !Task.isCancelled else { return }
            let snapshots = try fetchSnapshots()
            let liabilities = try fetchLiabilities()
            // Check history before allowing capture to replace any unreadable bytes.
            var points = try netWorthAccess?.points() ?? []
            let byID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            guard byID.count == accounts.count else { throw AccountStoreError.staleReview }
            let sorted = accounts.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            let rows = Dictionary(grouping: transactions, by: \.accountId)
            let anchors = Dictionary(grouping: snapshots, by: \.accountId)
            let service = BalanceService()
            var balances: [UUID: Money] = [:]
            for account in accounts {
                let hasMovement = rows[account.id]?.contains {
                    $0.status.affectsBalance && $0.amount.currency == account.currency
                } ?? false
                guard hasMovement || account.openingBalance != nil || anchors[account.id] != nil else { continue }
                balances[account.id] = service.balance(
                    for: .account(account.id), accounts: [account],
                    transactions: rows[account.id] ?? [], snapshots: anchors[account.id] ?? []
                ).totals.first
            }
            let pending = transactions.filter {
                $0.status.affectsBalance && byID[$0.accountId]?.currency != $0.amount.currency
            }
            let current = sorted.filter { !$0.isArchived }
            if let netWorthAccess, pending.isEmpty, current.contains(where: { balances[$0.id] != nil }) {
                let snapshot = NetWorthService.snapshot(
                    accounts: current, balancesByAccount: balances,
                    liabilitiesByAccount: NetWorthService.liabilitiesByAccount(liabilities),
                    currency: HomeCurrency.current()
                )
                netWorthAccess.record(snapshot, Date())
                points = try netWorthAccess.points()
            }
            loadedById = byID
            active = current
            archived = sorted.filter(\.isArchived)
            archivedRows = rows.filter { byID[$0.key]?.isArchived == true }
            balancesById = balances
            unresolved = pending
            netWorthPoints = points
            loadFailed = false
            hasLoaded = true
        } catch {
            guard request == loadID, !Task.isCancelled else { return }
            // No cross-session stale balances, pending rows, or history.
            active = []
            archived = []
            loadedById = [:]
            archivedRows = [:]
            balancesById = [:]
            netWorthPoints = []
            unresolved = []
            hasLoaded = false
            loadFailed = true
        }
    }

    var isEmpty: Bool { active.isEmpty && archived.isEmpty }

    var supportsRemoval: Bool { store != nil }

    func setArchived(_ value: Bool, id: UUID) async -> Bool {
        guard !isWriting, let expected = loadedById[id], expected.isArchived != value else { return false }
        isWriting = true
        defer { isWriting = false }
        var account = expected
        account.isArchived = value
        do {
            try await applyUpdate(account, expected)
            await load()
            return true
        } catch {
            writeError = String(localized: "Couldn't save. Please try again.")
            return false
        }
    }

    func rowsForRemoval(id: UUID) -> [Transaction] { archivedRows[id] ?? [] }

    func delete(id: UUID, destination: AccountRemovalDestination, reviewed: [Transaction]? = nil,
                expectedAccount: Account? = nil) async -> Bool {
        guard !isWriting, let store, let source = loadedById[id],
              expectedAccount == nil || source == expectedAccount else { return false }
        isWriting = true
        defer { isWriting = false }
        do {
            try await store.removeAccount(source, destination: destination, expectedRows: reviewed ?? rowsForRemoval(id: id))
            await load()
            return true
        } catch AccountStoreError.linkedAccount {
            writeError = String(localized: "accounts.delete.linked", defaultValue: "Keep this account archived while a balance anchor, transfer, mapping, goal, bill or debt depends on it.")
        } catch {
            writeError = String(localized: "accounts.delete.failed", defaultValue: "Nothing was moved or deleted. Refresh the accounts and check the destination before trying again.")
        }
        return false
    }
}

private struct RemovalReview: Identifiable {
    let account: Account
    let rows: [Transaction]
    var id: UUID { account.id }
}

/// Identifies which account sheet to present (add vs. edit a specific account).
private enum AccountSheet: Identifiable {
    case add
    case edit(Account)

    var id: String {
        switch self {
        case .add:            return "add"
        case .edit(let acct): return acct.id.uuidString
        }
    }
}


/// Screen listing the user's accounts/cards across banks, with add/edit/archive/delete.
///
/// Archiving is the primary retirement path. Only archived accounts offer a reviewed removal.
struct AccountListView: View {
    @StateObject private var viewModel: AccountListViewModel
    private let repository: any AccountRepository
    /// F8 — transaction source for the read-only account overview (recent activity per account).
    private let transactionRepository: (any TransactionRepository)?

    /// F20: fired after any account add/edit/delete so the app root can reload the SHARED `accounts`
    /// snapshot that the Transactions/manual-entry pickers read — otherwise a newly created account
    /// wouldn't appear there until the next cold launch.
    private let onAccountsChanged: (() -> Void)?

    /// FEAT-001 — user-entered non-cash assets (property, vehicle, investments). Optional + decoy-aware
    /// (nil during a duress/decoy session, matching `liabilityStore`, so real assets never surface there).
    private let manualAssetStore: ManualAssetStore?
    /// Home currency for the assets total header.
    private let homeCurrency: Currency

    /// B4 — the shared stealth-balance gate (S1/SH-027): same key `CurrencyAmount(hidden:)` callers read
    /// everywhere else, so the net-worth trend masks in lockstep with the rest of the app.
    @AppStorage(StealthGate.stealthDefaultsKey) private var stealthBalances = false

    @State private var sheet: AccountSheet?
    @State private var pendingDelete: RemovalReview?

    init(
        repository: any AccountRepository,
        transactionRepository: (any TransactionRepository)? = nil,
        liabilityStore: LiabilityStore? = nil,
        manualAssetStore: ManualAssetStore? = nil,
        homeCurrency: Currency = .omr,
        onAccountsChanged: (() -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: AccountListViewModel(
            repository: repository, transactionRepository: transactionRepository, liabilityStore: liabilityStore
        ))
        self.repository = repository
        self.transactionRepository = transactionRepository
        self.manualAssetStore = manualAssetStore
        self.homeCurrency = homeCurrency
        self.onAccountsChanged = onAccountsChanged
    }

    /// Seam for previews/tests that inject a pre-configured view model.
    init(viewModel: AccountListViewModel, repository: any AccountRepository, transactionRepository: (any TransactionRepository)? = nil, onAccountsChanged: (() -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.repository = repository
        self.transactionRepository = transactionRepository
        self.manualAssetStore = nil
        self.homeCurrency = .omr
        self.onAccountsChanged = onAccountsChanged
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Accounts")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            attemptAdd()
                        } label: {
                            Label("Add Account", systemImage: "plus")
                                .foregroundStyle(ThemeTokens.brand)
                        }
                    }
                }
                .sheet(item: $sheet) { which in
                    switch which {
                    case .add:
                        AccountEditView(repository: repository) { _ in
                            Task { await viewModel.load() }
                            onAccountsChanged?()
                        }
                    case .edit(let account):
                        AccountEditView(repository: repository, account: account) { _ in
                            Task { await viewModel.load() }
                            onAccountsChanged?()
                        }
                    }
                }
                .sheet(item: $pendingDelete) { review in
                    DeleteAccountSheet(
                        account: review.account, count: review.rows.count,
                        remainingAccounts: viewModel.active.filter {
                            $0.currency == review.account.currency && $0.id != IngestionComposition.unassignedAccountId
                        },
                        onConfirm: { destination in
                            guard await viewModel.delete(id: review.id, destination: destination, reviewed: review.rows, expectedAccount: review.account) else {
                                let error = viewModel.writeError
                                viewModel.writeError = nil
                                return error ?? String(localized: "Couldn't save. Please try again.")
                            }
                            pendingDelete = nil
                            onAccountsChanged?()
                            return nil
                        },
                        onCancel: { pendingDelete = nil }
                    )
                }
                .alert(String(localized: "Couldn't save. Please try again."), isPresented: Binding(
                    get: { viewModel.writeError != nil && pendingDelete == nil },
                    set: { if !$0 { viewModel.writeError = nil } }
                )) { Button("OK") { viewModel.writeError = nil } }
                .task { await viewModel.load() }
                .refreshable { await viewModel.load() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.loadFailed {
            ContentUnavailableView {
                Label(String(localized: "accounts.readFailed", defaultValue: "Couldn’t load accounts and balances."), systemImage: "exclamationmark.triangle")
            } actions: {
                Button("Try again") { Task { await viewModel.load() } }
            }
        } else if !viewModel.hasLoaded {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.isEmpty {
            ContentUnavailableView {
                Label("No accounts yet", systemImage: "creditcard")
            } description: {
                Text("Add a bank account, card, or cash wallet to start tracking it.")
            } actions: {
                Button("Add Account") { attemptAdd() }
                    .buttonStyle(.borderedProminent)
            }
        } else {
            List {
                if !viewModel.unresolved.isEmpty, let transactionRepository {
                    Section {
                        ForEach(viewModel.unresolved) { row in
                            NavigationLink {
                                TransactionDetailView(transaction: row, repository: transactionRepository,
                                                      accounts: viewModel.active + viewModel.archived) { _ in
                                    Task { await viewModel.load() }
                                    onAccountsChanged?()
                                }
                            } label: {
                                Label(row.date.formatted(date: .abbreviated, time: .shortened), systemImage: "exclamationmark.triangle")
                            }
                        }
                    } header: {
                        Text(String(localized: "posting.needsReview", defaultValue: "Not included in balances. Check the account and statement amount."))
                    }
                }
                // B4 — net-worth-over-time trend, the closest existing net-worth-adjacent surface (there
                // is no dedicated "Net Worth" screen). Shown whenever there's at least one account, since
                // its own empty/single/trend states already read calmly with no history yet.
                Section {
                    NetWorthTrendCard(points: viewModel.netWorthPoints, hidden: stealthBalances)
                }

                // FEAT-001 — reach the manual (non-cash) assets list. Withheld in a decoy session
                // (manualAssetStore is nil there), matching the liability/net-worth withholding.
                if let manualAssetStore {
                    Section {
                        NavigationLink {
                            ManualAssetListView(store: manualAssetStore, currency: homeCurrency)
                        } label: {
                            HStack(spacing: ThemeTokens.spaceMD) {
                                MuscatIcon(systemName: "house.and.flag", tone: .honey)
                                    .accessibilityHidden(true)
                                Text(String(localized: "My assets"))
                                    .font(ThemeTokens.fontBodyMedium)
                            }
                            .frame(minHeight: 44)
                        }
                    }
                }

                if !viewModel.active.isEmpty {
                    Section("Active") {
                        ForEach(viewModel.active) { account in
                            row(for: account)
                                .swipeActions(edge: .trailing) {
                                    Button {
                                        Task { if await viewModel.setArchived(true, id: account.id) { onAccountsChanged?() } }
                                    } label: {
                                        Label("Archive", systemImage: "archivebox")
                                    }
                                    .tint(ThemeTokens.semanticWarning)
                                }
                        }
                    }
                }

                if !viewModel.archived.isEmpty {
                    Section("Archived") {
                        ForEach(viewModel.archived) { account in
                            row(for: account)
                                .swipeActions(edge: .leading) {
                                    Button {
                                        Task { if await viewModel.setArchived(false, id: account.id) { onAccountsChanged?() } }
                                    } label: {
                                        Label("Unarchive", systemImage: "tray.and.arrow.up")
                                    }
                                    .tint(ThemeTokens.semanticCredit)
                                }
                                .swipeActions(edge: .trailing) {
                                    if viewModel.supportsRemoval, account.id != IngestionComposition.unassignedAccountId {
                                        Button(role: .destructive) {
                                            pendingDelete = RemovalReview(account: account, rows: viewModel.rowsForRemoval(id: account.id))
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                                }
                        }
                    }
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
        }
    }

    private func attemptAdd() { sheet = .add }

    /// F8: a tappable row that pushes the read-only account overview (balance + recent activity). Editing
    /// now lives behind an explicit button in that detail screen rather than firing on a row tap.
    private func row(for account: Account) -> some View {
        NavigationLink {
            AccountDetailView(
                account: account,
                balance: viewModel.balancesById[account.id],
                repository: repository,
                transactionRepository: transactionRepository,
                onChanged: {
                    Task { await viewModel.load() }
                    onAccountsChanged?()
                }
            )
        } label: {
            AccountRowView(account: account, balance: viewModel.balancesById[account.id], hiddenBalance: stealthBalances)
        }
    }

}

private struct DeleteAccountSheet: View {
    let account: Account
    let count: Int
    let remainingAccounts: [Account]
    let onConfirm: (AccountRemovalDestination) async -> String?
    let onCancel: () -> Void

    @State private var moveTo: AccountRemovalDestination?
    @State private var saving = false
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            Form {
                Text(String(localized: "accounts.delete.explainer",
                            defaultValue: "This removes the account permanently. Choose what happens to its transactions."))
                LabeledContent("Transactions", value: count.formatted())
                if count > 0 {
                    Picker(String(localized: "accounts.delete.moveTo", defaultValue: "Move transactions to"), selection: $moveTo) {
                        Text(String(localized: "Choose an account.")).tag(AccountRemovalDestination?.none)
                        Text(String(localized: "accounts.delete.inbox", defaultValue: "Leave unassigned in Inbox"))
                            .tag(Optional(AccountRemovalDestination.unassigned))
                        ForEach(remainingAccounts) { other in
                            Text(other.displayNameWithReference).tag(Optional(AccountRemovalDestination.account(other)))
                        }
                    }
                }
                if let failure { Text(failure).foregroundStyle(ThemeTokens.warningText) }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .navigationTitle(String(localized: "Delete \(account.localizedDisplayName)"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Delete", role: .destructive) {
                        guard !saving, let choice = (count == 0 ? AccountRemovalDestination.unassigned : moveTo) else { return }
                        saving = true
                        Task {
                            failure = await onConfirm(choice)
                            saving = false
                        }
                    }.disabled(saving || (count > 0 && moveTo == nil))
                }
            }
        }
    }
}

extension Transaction {
    func reassignedToAccount(_ accountId: UUID) -> Transaction { withAccountId(accountId) }
}

extension AccountType {
    var muscatTone: MuscatTone {
        switch self {
        case .debit: .sky
        case .credit: .iris
        case .savings: .mint
        case .cash: .honey
        }
    }
}

/// Keep the full amount together. Long labels and large text can use a second line.
struct AccountAmountRow<Details: View, Amount: View>: View {
    @ViewBuilder let details: () -> Details
    @ViewBuilder let amount: () -> Amount

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: ThemeTokens.spaceSM) {
                details()
                Spacer(minLength: 0)
                amount()
            }
            VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
                details()
                amount()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct AccountRowView: View {
    let account: Account
    var balance: Money? = nil
    /// S1/SH-027 — stealth-balance gate: the row's figure masks in lockstep with Home's hero card.
    var hiddenBalance: Bool = false

    var body: some View {
        AccountAmountRow {
            HStack(spacing: ThemeTokens.spaceSM + ThemeTokens.spaceXS) {
                MuscatIcon(systemName: account.type.systemImage, tone: account.type.muscatTone)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                    // Keep the last four digits visible even when several cards share a name.
                    Text(account.displayNameWithReference)
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(ThemeTokens.textPrimary)
                    Text(subtitle)
                        .font(ThemeTokens.fontSubheadline)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
            }
        } amount: {
            VStack(alignment: .trailing, spacing: ThemeTokens.spaceXS) {
                if let balance {
                    CurrencyAmount(balance, hidden: hiddenBalance, symbolHeight: 14)
                        .font(ThemeTokens.fontBodyMedium)
                        .foregroundStyle(balance.isNegative ? ThemeTokens.selectedDebit : ThemeTokens.textPrimary)
                        .monospacedDigit()
                }
                Text(account.currency.code)
                    .font(ThemeTokens.fontCaption)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
        }
        .frame(minHeight: 44)
        // S7 — honor the user's list density (was a fixed XS pad, frozen at compact).
        .listRowDensity()
    }

    /// "Bank Muscat · Current / Debit", or just the type for cash (which has no bank).
    private var subtitle: String {
        if let bank = account.bankName, !bank.isEmpty {
            return "\(bank) · \(account.type.displayName)"
        }
        return account.type.displayName
    }
}

// MARK: - Previews

@MainActor private func sampleAccountListViewModel() -> AccountListViewModel {
    AccountListViewModel(fetchAccounts: { SampleData.accounts })
}

#Preview("Light") {
    let env = AppEnvironment.preview()
    return AccountListView(viewModel: sampleAccountListViewModel(), repository: env.accountRepository)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    let env = AppEnvironment.preview()
    return AccountListView(viewModel: sampleAccountListViewModel(), repository: env.accountRepository)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    let env = AppEnvironment.preview()
    return AccountListView(repository: env.accountRepository)
        .environmentObject(env)
        .environmentObject(env.featureFlags)
}
