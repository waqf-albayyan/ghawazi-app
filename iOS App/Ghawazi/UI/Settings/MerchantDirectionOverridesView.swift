// Advanced (#111): per-merchant direction overrides — pin a merchant to always-debit / always-credit.
import SwiftUI

struct MerchantDirectionOverridesView: View {
    @ObservedObject var store: MerchantDirectionOverrideStore
    /// Live transactions for the optional retro-apply (#110 reuse).
    let repository: any TransactionRepository

    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var read = LedgerReadState<[BulkRuleApplicator.Change]>()
    @State private var readFailed = false
    @State private var busy = false
    @State private var failed = false
    @State private var merchant = ""
    @State private var direction: TransactionDirection = .credit
    @State private var applyToHistory = true
    @State private var statusNote: String?

    var body: some View {
        Form {
            Section {
                TextField("Merchant", text: $merchant)
                    .autocorrectionDisabled()
                Picker("Always treat as", selection: $direction) {
                    Text("Debit").tag(TransactionDirection.debit)
                    Text("Credit").tag(TransactionDirection.credit)
                }
                .pickerStyle(.segmented)
                Toggle("Also update existing transactions", isOn: $applyToHistory)
                Button("Add override") { Task { await add() } }
                    .disabled(merchant.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("New override")
            } footer: {
                Text("A refund, top-up, or salary a bank phrases ambiguously can be pinned here so it always records with the right sign.")
            }

            if busy {
                ProgressView()
            } else if readFailed {
                LedgerReadFailure { readFailed = !store.retryLoad() }
            } else if failed {
                LedgerReadFailure { Task { await add() } }
            } else if let statusNote {
                Section { Text(statusNote).font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.semanticCredit) }
            }

            if !readFailed && !store.overrides.isEmpty {
                Section("Your overrides") {
                    ForEach(store.overrides) { override in
                        HStack {
                            Text(override.merchant).font(ThemeTokens.fontBodyMedium)
                            Spacer()
                            Text(override.direction == .debit ? String(localized: "Debit") : String(localized: "Credit"))
                                .font(ThemeTokens.fontFootnote)
                                .foregroundStyle(override.direction == .debit ? ThemeTokens.selectedDebit : ThemeTokens.selectedCredit)
                        }
                    }
                    .onDelete { offsets in offsets.map { store.overrides[$0] }.forEach(store.remove) }
                }
            }
        }
        .disabled(busy)
        .onDisappear { read.invalidate() }
        .onAppear { readFailed = !store.retryLoad() }
        .navigationTitle("Direction overrides")
    }

    private func add() async {
        let name = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !MerchantNormalizer.fold(name).isEmpty else { return }
        busy = true
        defer { busy = false }
        statusNote = nil
        failed = false
        let scope = LedgerReadScope(environment: env)
        guard scope.allowsRead() else { return }
        var changes: [BulkRuleApplicator.Change] = []
        if applyToHistory {
            guard let loaded = await read.reload(scope: scope, isEmpty: \.isEmpty, read: {
                let all = try await repository.fetchAll()
                return BulkRuleApplicator().directionChanges(merchant: name, direction: direction, in: all)
            }) else { failed = true; return }
            changes = loaded
        }
        readFailed = !store.set(merchant: name, direction: direction)
        guard !readFailed else { return }
        var note = String(localized: "Override saved. New transactions for this merchant will use it.")
        if applyToHistory {
            var applied = 0
            var failed = 0
            for change in changes {
                guard read.current != nil else { return }
                do { try await repository.update(change.after); applied += 1 } catch { failed += 1 }
            }
            // E-2a: per-row failures were previously swallowed — the note claimed full success even when
            // some rows didn't write. Surface the failure count so the user isn't misled.
            note = failed > 0
                ? String(format: String(localized: "merchant.override.applyResult.partial", defaultValue: "Override saved. Updated %d, failed %d."), applied, failed)
                : String(format: String(localized: "Override saved. Updated %d existing transaction(s)."), applied)
        }
        merchant = ""
        statusNote = note
    }
}

#Preview {
    NavigationStack {
        MerchantDirectionOverridesView(store: MerchantDirectionOverrideStore(),
                                       repository: AppEnvironment.preview().repository)
            .environmentObject(AppEnvironment.preview())
    }
}
