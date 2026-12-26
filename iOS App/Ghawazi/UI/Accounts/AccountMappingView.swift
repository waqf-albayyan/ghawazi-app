// One-time prompt that lets the user assign each newly-seen bank sender to one of their accounts.
import SwiftUI

/// Lists the senders the `AccountMapper` flagged as pending and lets the user map each to an account.
/// Once mapped, that sender's future messages auto-map and it disappears from this list.
///
/// Re-read active accounts before offering the picker and before committing a mapping.
/// A failed read must never appear to be an empty list or dismiss the pending sender.
///
/// LP-5 (spec §5) — this is also the surface a staged partial parse (`PendingParse`, design decision A)
/// missing `.institution` links out to from the review queue's completion sheet
/// (`StagedPartialCompletionView` in `ReviewQueueView.swift`): "reuse it, do not build a second surface."
/// A staged partial's missing institution never blocks its own completion (only amount/direction do —
/// `IngestionService.makeTransaction` already falls back to the unmapped inbox account), so that link is
/// a secondary, non-blocking action, not a required step.
struct AccountMappingView: View {
    let mapper: AccountMapper
    let accounts: [Account]
    @EnvironmentObject private var env: AppEnvironment
    var onChange: (() -> Void)?

    private struct MappingChoices {
        let accounts: [Account]
        let pending: [SenderDescriptor]
    }

    @StateObject private var read = LedgerReadState<MappingChoices>()
    @State private var attempt = 0
    @State private var saving = false
    @State private var saveFailed = false
    @State private var selection: [String: UUID] = [:]   // mapping key → chosen account

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Map Senders")
                .navigationBarTitleDisplayMode(.inline)
                .task(id: attempt) { await refresh() }
                .onDisappear { read.invalidate() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if saveFailed {
            VStack {
                Text(String(localized: "Couldn't save. Please try again."))
                Button(String(localized: "Try again")) { saveFailed = false; attempt += 1 }
                    .frame(minHeight: 44)
            }
        } else if let choices = read.current {
            picker(accounts: choices.accounts, pending: choices.pending)
                .disabled(saving)
        } else if read.phase == .loading {
            ProgressView()
        } else {
            LedgerReadFailure(lastSuccess: read.lastSuccess) { attempt += 1 }
        }
    }

    @ViewBuilder
    private func picker(accounts: [Account], pending: [SenderDescriptor]) -> some View {
        if pending.isEmpty {
            ContentUnavailableView(
                "Nothing to map",
                systemImage: "checkmark.circle",
                description: Text("New bank senders appear here the first time they arrive.")
            )
        } else if accounts.isEmpty {
            ContentUnavailableView(
                "No accounts yet",
                systemImage: "creditcard",
                description: Text("Add an account before mapping senders to it.")
            )
        } else {
            List {
                ForEach(pending) { descriptor in
                    Section(descriptor.displayName) {
                        Picker("Account", selection: binding(for: descriptor.key)) {
                            Text("Choose…").tag(UUID?.none)
                            ForEach(accounts) { account in
                                // Last-4 assist (feature request, 2026-07-31): this is precisely where a
                                // multi-card user needs to tell two same-bank rows apart before assigning a
                                // sender to one of them.
                                Text(account.displayNameWithReference).tag(Optional(account.id))
                            }
                        }
                        Button("Map to this account") { Task { await assign(descriptor) } }
                            .disabled(!accounts.contains { $0.id == selection[descriptor.key] })
                    }
                }
            }
            .muscatPage()
        }
    }

    private func refresh() async {
        await read.reload(scope: LedgerReadScope(environment: env), isEmpty: { $0.pending.isEmpty }) {
            let active = try await env.accountRepository.fetchAll()
            return MappingChoices(accounts: active, pending: try mapper.pendingMappingsChecked())
        }
    }

    private func assign(_ descriptor: SenderDescriptor) async {
        guard !saving, let accountId = selection[descriptor.key],
              let displayed = read.current?.accounts.first(where: { $0.id == accountId }) else { return }
        saving = true
        defer { saving = false }
        await refresh()
        guard let choices = read.current else { return }
        guard choices.accounts.contains(displayed), choices.pending.contains(descriptor) else {
            selection[descriptor.key] = nil
            return
        }
        // Sender assignments affect future messages only. Never infer ownership of historical inbox rows.
        do {
            try mapper.assignChecked(accountId, toKey: descriptor.key, expecting: descriptor)
            selection[descriptor.key] = nil
            await refresh()
            if read.current != nil { onChange?() }
        } catch {
            saveFailed = true
        }
    }

    /// JI-09 — batch-move every transaction currently sitting in the shared inbox account to
    /// `accountId`. No-op unless the repository also conforms to `BatchUpdatingTransactionRepository`
    /// (the production `TransactionStore` does).
    @discardableResult
    static func reassignInboxTransactions(
        to accountId: UUID, inboxAccountId: UUID, repository: any TransactionRepository
    ) async -> Result<[UUID], Error> {
        guard let batch = repository as? any BatchUpdatingTransactionRepository else { return .success([]) }
        do {
            let all = try await repository.fetchAll()
            let matches = all.filter { $0.accountId == inboxAccountId }.map { $0.reassignedToAccount(accountId) }
            guard !matches.isEmpty else { return .success([]) }
            return .success(try await batch.update(matches))
        } catch {
            return .failure(error)
        }
    }

    private func binding(for key: String) -> Binding<UUID?> {
        Binding(
            get: { selection[key] },
            set: { selection[key] = $0 }
        )
    }
}

// MARK: - Preview

/// Builds a mapper pre-seeded with one pending sender so the populated state is visible. Kept in a
/// plain closure (not the `#Preview` ViewBuilder) so the seeding side effect is well-formed.
private enum AccountMappingPreviewData {
    static func seededMapper() -> AccountMapper {
        let mapper = AccountMapper(fallbackAccountId: UUID(), store: InMemoryAccountMappingStore())
        _ = mapper.resolveForIngestion(
            ParseResult(
                rawMessage: "Bank Muscat: debited OMR 12.500 at LULU",
                senderId: "BankMuscat",
                bankId: "bank-muscat",
                importSource: .shortcutsSMS,
                amount: ParsedField(value: Money(amountMinor: 12_500, currency: .omr), confidence: .high),
                direction: ParsedField(value: .debit, confidence: .high),
                date: ParsedField(value: Date(), confidence: .high),
                accountRef: ParsedField(value: "1234", confidence: .high)
            )
        )
        return mapper
    }
}

#Preview {
    AccountMappingView(mapper: AccountMappingPreviewData.seededMapper(), accounts: SampleData.accounts)
        .environmentObject(AppEnvironment.preview())
}
