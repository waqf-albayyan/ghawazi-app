// J1-06 — browsable Recently-Deleted bin: restore a soft-deleted transaction or purge it for good.
// Not mounted anywhere yet; another pass wires a nav link to it (Settings/Transactions).
import SwiftUI

/// Lists everything currently sitting in the on-device Recently-Deleted bin (`RecentlyDeletedStore`) with
/// a Restore and a permanent "Delete Permanently" action per row, plus an "Empty" action for the whole
/// bin. Deliberately simple (a plain list, no paging) — the bin is already capped by its 30-day retention
/// window rather than by row count, and by design (J1-06) never carries the deleted transaction's raw
/// source text, so there is nothing here as sensitive as `RawMessageView` guards.
///
/// `repository` is the same store the rest of Transactions uses; restoring calls its `insert` directly —
/// the same write `TransactionListView`'s in-session Undo performs — then removes the bin entry.
struct RecentlyDeletedView: View {
    @ObservedObject var store: RecentlyDeletedStore
    let repository: any TransactionRepository

    @State private var restoringId: UUID?
    @State private var errorMessage: String?
    @State private var showingEmptyConfirm = false

    init(repository: any TransactionRepository, store: RecentlyDeletedStore) {
        self.repository = repository
        self.store = store
    }

    var body: some View {
        Group {
            if store.entries.isEmpty {
                ContentUnavailableView {
                    Label(String(localized: "recentlyDeleted.empty.title", defaultValue: "Nothing deleted recently"), systemImage: "trash")
                } description: {
                    Text(String(localized: "recentlyDeleted.empty.message", defaultValue: "Deleted transactions stay here for 30 days before they're gone for good."))
                }
            } else {
                List {
                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(ThemeTokens.warningText)
                        }
                    }
                    Section {
                        ForEach(store.entries) { entry in
                            row(for: entry)
                        }
                    } footer: {
                        Text(String(localized: "recentlyDeleted.retention.footer", defaultValue: "Deleted transactions are kept for 30 days, then removed automatically."))
                    }
                }
                .muscatPage()
                .listStyle(.plain)
            }
        }
        .navigationTitle(String(localized: "recentlyDeleted.title", defaultValue: "Recently Deleted"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !store.entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "recentlyDeleted.emptyAction", defaultValue: "Empty"), role: .destructive) {
                        showingEmptyConfirm = true
                    }
                }
            }
        }
        .confirmationDialog(
            String(localized: "recentlyDeleted.emptyConfirm.title", defaultValue: "Permanently delete everything in Recently Deleted?"),
            isPresented: $showingEmptyConfirm,
            titleVisibility: .visible
        ) {
            Button(String(localized: "recentlyDeleted.emptyAction", defaultValue: "Empty"), role: .destructive) {
                store.clear()
            }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "recentlyDeleted.emptyConfirm.message", defaultValue: "This can't be undone."))
        }
    }

    @ViewBuilder
    private func row(for entry: DeletedTransaction) -> some View {
        let transaction = entry.transaction
        let merchant = transaction.merchantName?.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack {
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(merchant?.isEmpty == false ? merchant! : String(localized: "Unknown merchant"))
                    .font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.textPrimary)
                Text("\(transaction.displaySignPrefix)\(transaction.amount.displayString()) · \(entry.deletedAt.formatted(date: .abbreviated, time: .omitted))")
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }
            Spacer()
            if restoringId == entry.id {
                ProgressView()
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                store.remove(id: entry.id)
            } label: {
                Label(String(localized: "recentlyDeleted.deletePermanently", defaultValue: "Delete Permanently"), systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await restore(entry) }
            } label: {
                Label(String(localized: "recentlyDeleted.restore", defaultValue: "Restore"), systemImage: "arrow.uturn.backward")
            }
            .tint(ThemeTokens.semanticCredit)
            .disabled(restoringId != nil)
        }
    }

    /// Re-insert the entry's transaction through the repository (mirrors the in-session Undo write) and
    /// drop it from the bin only once that write actually succeeds.
    private func restore(_ entry: DeletedTransaction) async {
        guard restoringId == nil else { return }
        restoringId = entry.id
        errorMessage = nil
        do {
            try await repository.insert(entry.transaction)
            store.remove(id: entry.id)
        } catch {
            errorMessage = String(localized: "recentlyDeleted.restoreFailed", defaultValue: "Couldn't restore this transaction. Please try again.")
        }
        restoringId = nil
    }
}

// MARK: - Preview

#Preview {
    let store = RecentlyDeletedStore(defaults: UserDefaults(suiteName: "preview.recentlyDeleted")!)
    store.add(Transaction(
        accountId: UUID(),
        amount: Money(amountMinor: 12_500, currency: .omr),
        direction: .debit,
        date: Date(),
        merchantName: "Lulu Hypermarket"
    ))
    return NavigationStack {
        RecentlyDeletedView(repository: AppEnvironment.preview().repository, store: store)
    }
}
