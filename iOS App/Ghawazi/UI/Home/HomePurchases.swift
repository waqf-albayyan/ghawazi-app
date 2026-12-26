import SwiftUI

/// Observe the stores themselves so hiding an account or locking a category
/// immediately invalidates rows, including when Home stays mounted in a tab.
struct HomePurchases: View {
    let purchases: [HomePresentation.Purchase]
    let categories: [Category]
    @ObservedObject var hidden: HiddenAccountStore
    @ObservedObject var locks: CategoryPrivacyLockStore
    @ObservedObject var lock: AppLockService
    let open: (UUID) -> Void

    private var privacy: HomePresentation.Privacy {
        .init(hidden: hidden.hiddenIds, locked: locks.lockedIds,
              concealed: lock.isLocked || !hidden.canPreview || !locks.canPreview)
    }

    var body: some View {
        ForEach(privacy.visible(purchases)) { purchase in
            Button {
                guard privacy.allows(account: purchase.row.accountId, categories: purchase.categoryIDs) else { return }
                open(purchase.id)
            } label: {
                TransactionRowView(row: purchase.row,
                                   category: categories.first { $0.id == purchase.row.categoryId },
                                   showsDate: false)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Resolve fresh, by id, so a correction never starts from an old dashboard snapshot.
struct HomePurchaseDetail: View {
    let id: UUID
    let repository: any TransactionRepository
    let accounts: [Account]
    let categories: [Category]
    @ObservedObject var hidden: HiddenAccountStore
    @ObservedObject var locks: CategoryPrivacyLockStore
    @ObservedObject var lock: AppLockService
    let saved: () -> Void
    @AppStorage(HomeViewModel.balanceHiddenDefaultsKey) private var stealth = false
    @State private var loaded: Transaction?
    @State private var finished = false

    private func canPresent(_ transaction: Transaction) -> Bool {
        let parents = Dictionary(categories.compactMap { category in
            category.parentId.map { (category.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let privacy = HomePresentation.Privacy(hidden: hidden.hiddenIds, locked: locks.lockedIds,
            concealed: stealth || lock.isLocked || !hidden.canPreview || !locks.canPreview)
        return accounts.contains { $0.id == transaction.accountId } &&
            privacy.allows(account: transaction.accountId,
                           categories: HomePresentation.Purchase.categoryIDs(transaction, parents: parents))
    }

    var body: some View {
        Group {
            if let loaded, canPresent(loaded) {
                TransactionDetailView(transaction: loaded, repository: repository, accounts: accounts,
                                      categories: categories, onSaved: { _ in saved() })
            } else if finished {
                ContentUnavailableView("home.previewChanged", systemImage: "eye.slash")
            } else {
                ProgressView()
            }
        }
        .task(id: id) {
            defer { finished = true }
            guard !stealth, !lock.isLocked else { return }
            if let transaction = try? await repository.fetch(id: id), !Task.isCancelled,
               canPresent(transaction) {
                loaded = transaction
            }
        }
    }
}
