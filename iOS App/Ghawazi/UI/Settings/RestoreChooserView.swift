// Archive labels
import SwiftUI
import UniformTypeIdentifiers

enum ArchiveLabels {
    static var title: String { String(localized: "archive.title", defaultValue: "Export data") }
    static var full: String { String(localized: "archive.full", defaultValue: "Complete portable backup") }
    static var fullDetail: String { String(localized: "archive.fullDetail", defaultValue: "Includes all financial sections, account details, saved bank messages and the privacy log. Only financial sections are restored. Keep this file private.") }
    static var scope: String { String(localized: "archive.scope", defaultValue: "Share selected records") }
    static var scopeDetail: String { String(localized: "archive.scopeDetail", defaultValue: "Includes IDs, account type and currency, dates, amounts, original currency, direction, status, confidence and flags. Schedules include frequency. Names, notes, messages, transfers and the privacy log are omitted. This is a partial copy.") }
    static var expense: String { String(localized: "archive.expense", defaultValue: "Expenses") }
    static var income: String { String(localized: "archive.income", defaultValue: "Income") }
    static var schedule: String { String(localized: "archive.schedule", defaultValue: "Bills and subscriptions by next due date") }
    static var allDates: String { String(localized: "archive.allDates", defaultValue: "All dates") }
    static var start: String { String(localized: "archive.start", defaultValue: "From") }
    static var end: String { String(localized: "archive.end", defaultValue: "Through") }
    static var password: String { String(localized: "archive.password", defaultValue: "Passphrase") }
    static var secret: String { String(localized: "archive.secret", defaultValue: "Use at least 8 characters. Save the passphrase separately. Ghawazi cannot recover it.") }
    static var review: String { String(localized: "archive.review", defaultValue: "Review encrypted file") }
    static var share: String { String(localized: "archive.share", defaultValue: "Share encrypted file") }
    static var cancel: String { String(localized: "archive.cancel", defaultValue: "Cancel") }
    static var empty: String { String(localized: "archive.empty", defaultValue: "No matching records. Change the dates or selection.") }
    static var failed: String { String(localized: "archive.failed", defaultValue: "Could not verify the file. Check available space and unlock the device, then try again.") }
    static var limit: String { String(localized: "archive.limit", defaultValue: "This file exceeds the safe size limit. Keep the original and try a smaller export.") }
    static var sample: String { String(localized: "archive.sample", defaultValue: "Includes sample transactions. Do not rely on them as real amounts.") }
    static var incomplete: String { String(localized: "archive.incomplete", defaultValue: "Only some records were restored. Automatic backups remain paused until you restore a complete copy or confirm a fresh start.") }
    static var chooser: String { String(localized: "archive.chooser", defaultValue: "Restore data") }
    static var pick: String { String(localized: "archive.pick", defaultValue: "Choose a backup file") }
    static var local: String { String(localized: "archive.local", defaultValue: "On this device") }
    static var cloud: String { String(localized: "archive.cloud", defaultValue: "iCloud Drive") }
    static var discover: String { String(localized: "archive.discover", defaultValue: "Check copies again") }
    static var verified: String { String(localized: "archive.verified", defaultValue: "Verified on this device") }
    static var unavailable: String { String(localized: "archive.unavailable", defaultValue: "Unavailable or could not be verified") }
    static var missing: String { String(localized: "archive.missing", defaultValue: "No copy found") }
    static var key: String { String(localized: "archive.key", defaultValue: "Unlock the device and check iCloud Keychain. The original key is required.") }
    static var portability: String { String(localized: "archive.portability", defaultValue: "Automatic copies need the original key. Verification here does not confirm access on another device. For an independent copy, export a complete backup with a passphrase.") }
    static var unlock: String { String(localized: "archive.unlock", defaultValue: "Open and review") }
    static var inspection: String { String(localized: "archive.inspection", defaultValue: "Review changes") }
    static var merge: String { String(localized: "archive.merge", defaultValue: "New records will be added. Conflicts keep your local data unless you choose the file. Purged messages stay deleted.") }
    static var replace: String { String(localized: "archive.replace", defaultValue: "This recovery copy replaces all financial sections, including local changes. Local-only records will be removed. Purged messages stay deleted.") }
    static var notCovered: String { String(localized: "archive.notCovered", defaultValue: "Outside this file. Unchanged.") }
    static var incoming: String { String(localized: "archive.incoming", defaultValue: "In file") }
    static var add: String { String(localized: "archive.add", defaultValue: "Additions") }
    static var conflicts: String { String(localized: "archive.conflicts", defaultValue: "Conflicts") }
    static var replaceCount: String { String(localized: "archive.replaceCount", defaultValue: "Replaced or removed") }
    static var rejected: String { String(localized: "archive.rejected", defaultValue: "Rejected records") }
    static var choose: String { String(localized: "archive.choose", defaultValue: "Use file for conflicting records") }
    static var whole: String { String(localized: "archive.whole", defaultValue: "Replace this entire section from the file") }
    static var confirm: String { String(localized: "archive.confirm", defaultValue: "Apply these changes") }
    static var stale: String { String(localized: "archive.stale", defaultValue: "Data changed or verification failed. Check the file and review again before restoring.") }
    static var accounts: String { String(localized: "archive.accounts", defaultValue: "Accounts") }
    static var transactions: String { String(localized: "archive.transactions", defaultValue: "Transactions") }
    static var islamicFinance: String { String(localized: "archive.islamicFinance", defaultValue: "Islamic finance") }
    static var nisabSettings: String { String(localized: "archive.nisabSettings", defaultValue: "Nisab settings") }
    static var goals: String { String(localized: "archive.goals", defaultValue: "Goals") }
    static var recurringItems: String { String(localized: "archive.recurringItems", defaultValue: "Recurring items") }
    static var liabilities: String { String(localized: "archive.liabilities", defaultValue: "Liabilities") }
    static var sharing: String { String(localized: "archive.sharing", defaultValue: "Shared finances") }
    static var recurringEnvelopes: String { String(localized: "archive.recurringEnvelopes", defaultValue: "Recurring envelopes") }
    static var manualAssets: String { String(localized: "archive.manualAssets", defaultValue: "Manual assets") }
    static var budgets: String { String(localized: "archive.budgets", defaultValue: "Budgets") }
    static var salary: String { String(localized: "archive.salary", defaultValue: "Salary") }

    static func title(_ domain: DurabilityDomainID) -> String {
        switch domain {
        case .accounts: return accounts
        case .transactions: return transactions
        case .islamicFinance: return islamicFinance
        case .nisabSettings: return nisabSettings
        case .goals: return goals
        case .recurringItems: return recurringItems
        case .liabilities: return liabilities
        case .sharing: return sharing
        case .recurringEnvelopes: return recurringEnvelopes
        case .manualAssets: return manualAssets
        case .budgets: return budgets
        case .salary: return salary
        }
    }
}

extension ArchiveLabels {
    static func message(_ error: Error) -> String {
        switch error {
        case BackupError.importTooLarge, DurabilityArchiveError.archiveTooLarge: return limit
        case BackupError.keychainUnavailable: return key
        case BackupError.noBackupFound: return missing
        case DurabilityArchiveError.restoreVerificationFailed: return stale
        case let backup as BackupError: return backup.localizedDescription
        default: return failed
        }
    }
}

struct RestoreChooserView: View {
    let service: BackupService
    let onRestored: @MainActor (Int, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedRows: [DurabilityDomainID: Set<UUID>] = [:]
    @State private var picker = false
    @State private var picked: Data?
    @State private var password = ""
    @State private var plan: ReviewedRestore?
    @State private var prefer: Set<DurabilityDomainID> = []
    @State private var status: [BackupCopies.Location: String] = [:]
    @State private var errorMessage: String?
    @State private var work: Task<Void, Never>?
    @State private var applying = false
    @State private var confirm = false
    @State private var refresh = 0

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    if let plan {
                        review(plan)
                    } else if let picked {
                        SecureField(ArchiveLabels.password, text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(ArchiveLabels.unlock) { inspect(picked, password: password) }
                            .disabled(password.isEmpty)
                    } else {
                        Section {
                            ForEach(BackupCopies.availableLocations(), id: \.self) { location in
                                Button {
                                    read(location: location)
                                } label: {
                                    VStack(alignment: .leading) {
                                        Text(location == .local ? ArchiveLabels.local : ArchiveLabels.cloud)
                                        if let value = status[location] {
                                            Text(value).font(.footnote).foregroundStyle(.secondary)
                                        } else {
                                            ProgressView()
                                        }
                                    }
                                    .accessibilityElement(children: .combine)
                                }
                            }
                            Button(ArchiveLabels.discover) { refresh += 1 }
                            Text(ArchiveLabels.portability)
                        }
                        Button(ArchiveLabels.pick) { picker = true }
                    }
                }
                .disabled(work != nil)
                if work != nil { ProgressView() }
                if let errorMessage { Text(errorMessage) }
                if plan != nil || picked != nil {
                    Button(ArchiveLabels.cancel, role: .cancel) { reset() }
                        .disabled(work != nil)
                }
            }
            .navigationTitle(ArchiveLabels.chooser)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ArchiveLabels.cancel) { work?.cancel(); dismiss() }.disabled(applying)
                }
            }
            .fileImporter(isPresented: $picker, allowedContentTypes: [.data]) { result in
                do { read(url: try result.get()) }
                catch CocoaError.userCancelled { }
                catch { errorMessage = ArchiveLabels.message(error) }
            }
            .confirmationDialog(ArchiveLabels.confirm, isPresented: $confirm, titleVisibility: .visible) {
                if let plan {
                    Button(ArchiveLabels.confirm, role: .destructive) { apply(plan) }
                }
                Button(ArchiveLabels.cancel, role: .cancel) {}
            }
            .task(id: refresh) { await discover() }
        }
        .interactiveDismissDisabled(applying)
        .onDisappear { if !applying { work?.cancel(); reset() } }
    }

    @ViewBuilder
    private func review(_ plan: ReviewedRestore) -> some View {
        let replacing = plan.purpose == .recoverySnapshot
        Section(ArchiveLabels.inspection) {
            Text(replacing ? ArchiveLabels.replace : ArchiveLabels.merge)
            if replacing { Text(plan.createdAt.formatted()).environment(\.layoutDirection, .leftToRight) }
        }
        ForEach(plan.domains) { domain in
            Section(ArchiveLabels.title(domain.id)) {
                if let incoming = domain.incoming {
                    LabeledContent(ArchiveLabels.incoming, value: incoming.formatted())
                    LabeledContent(ArchiveLabels.add, value: domain.additions.formatted())
                    LabeledContent(ArchiveLabels.conflicts, value: domain.conflicts.formatted())
                    if replacing {
                        let count = domain.removals + (domain.compound ? 0 : domain.conflicts)
                        LabeledContent(ArchiveLabels.replaceCount, value: count.formatted())
                    } else if domain.conflicts > 0 && (domain.id == .accounts || domain.id == .transactions) {
                        let rows = plan.rowConflicts.filter {
                            $0.entity == (domain.id == .accounts ? .account : .transaction)
                        }
                        if !rows.isEmpty {
                            DisclosureGroup(ArchiveLabels.choose) {
                                BackupRestoreConflictView(conflicts: rows, selected: Binding(
                                    get: { selectedRows[domain.id] ?? [] },
                                    set: { selectedRows[domain.id] = $0 }
                                ))
                            }
                        }
                    } else if domain.conflicts > 0 {
                        Toggle(domain.compound ? ArchiveLabels.whole : ArchiveLabels.choose, isOn: Binding(
                            get: { prefer.contains(domain.id) },
                            set: { use in
                                if use { prefer.insert(domain.id) } else { prefer.remove(domain.id) }
                            }
                        ))
                    }
                    if domain.rejected > 0 {
                        LabeledContent(ArchiveLabels.rejected, value: domain.rejected.formatted())
                    }
                } else { Text(ArchiveLabels.notCovered) }
            }
        }
        Button(ArchiveLabels.confirm, role: .destructive) { confirm = true }
    }

    private func discover() async {
        status = [:]
        for location in BackupCopies.availableLocations() {
            do {
                let file = try await location.destination()
                guard let bytes = try await file.read() else { throw BackupError.noBackupFound }
                let date = try await service.verifiedCopyDate(bytes)
                try Task.checkCancellation()
                status[location] = ArchiveLabels.verified + (date.map { " · ⁦" + $0.formatted() + "⁩" } ?? "")
            } catch {
                if Task.isCancelled { return }
                switch error {
                case BackupError.noBackupFound: status[location] = ArchiveLabels.missing
                case BackupError.keychainUnavailable, BackupError.wrongPassword: status[location] = ArchiveLabels.key
                default: status[location] = ArchiveLabels.unavailable
                }
            }
        }
    }

    private func read(location: BackupCopies.Location? = nil, url: URL? = nil) {
        errorMessage = nil
        work = Task {
            defer { work = nil }
            do {
                let bytes: Data
                if let location {
                    let file = try await location.destination()
                    guard let copy = try await file.read() else { throw BackupError.noBackupFound }
                    bytes = copy
                } else if let url {
                    bytes = try await service.readPickedBackup(url)
                } else { return }
                try Task.checkCancellation()
                do {
                    plan = try await service.reviewRestore(bytes)
                } catch BackupError.keychainUnavailable where url != nil {
                    picked = bytes
                } catch BackupError.wrongPassword where url != nil {
                    picked = bytes
                }
            } catch {
                if !Task.isCancelled {
                    if location != nil, (error as? BackupError) == .wrongPassword {
                        errorMessage = ArchiveLabels.key
                    } else {
                        errorMessage = ArchiveLabels.message(error)
                    }
                }
            }
        }
    }

    private func inspect(_ data: Data, password: String) {
        errorMessage = nil
        work = Task {
            defer { work = nil }
            do {
                plan = try await service.reviewRestore(data, password: password)
                picked = nil
                self.password = ""
            } catch { errorMessage = ArchiveLabels.message(error) }
        }
    }

    private func apply(_ plan: ReviewedRestore) {
        guard work == nil else { return }
        applying = true
        let prefer = self.prefer, selectedRows = self.selectedRows
        work = Task {
            defer { applying = false; work = nil }
            do {
                try await service.applyReviewed(plan, preferDomains: prefer, selectedRows: selectedRows)
                func count(_ id: DurabilityDomainID) -> Int {
                    guard let domain = plan.domains.first(where: { $0.id == id }) else { return 0 }
                    if plan.purpose == .recoverySnapshot { return domain.incoming ?? 0 }
                    return domain.additions + (prefer.contains(id) ? domain.conflicts : (selectedRows[id]?.count ?? 0))
                }
                if PersistenceController.needsRecoveryRestore(),
                   plan.domains.contains(where: { $0.incoming == nil || $0.rejected > 0 }) {
                    reset()
                    errorMessage = ArchiveLabels.incomplete
                    return
                }
                onRestored(count(.accounts), count(.transactions))
                dismiss()
            } catch {
                reset()
                errorMessage = ArchiveLabels.message(error)
            }
        }
    }

    private func reset() {
        password = ""
        picked = nil
        selectedRows = [:]
        prefer = []
        plan = nil
        errorMessage = nil
    }
}
