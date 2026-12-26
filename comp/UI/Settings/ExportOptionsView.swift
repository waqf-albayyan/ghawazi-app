import SwiftUI
import UIKit

/// Shares only a protected, verified snapshot. Filters cannot change between review and sharing.
struct ExportOptionsView: View {
    let service: LocalDataExportService
    @State private var full = false
    @State private var accounts: [Account]?
    @State private var accountsFailed = false
    @State private var accountID: UUID?
    @State private var expenses = true
    @State private var incomes = false
    @State private var schedules = false
    @State private var allDates = false
    @State private var start = ReportingService.reportCalendar.dateInterval(of: .month, for: Date())?.start ?? Date()
    @State private var end = Date()
    @State private var password = ""
    @State private var preview: ProtectedShare?
    @State private var sharing = false
    @State private var errorMessage: String?
    @State private var preparing: Task<Void, Never>?
    private let calendar = ReportingService.reportCalendar

    var body: some View {
        Form {
            if let preview {
                Section {
                    Text(preview.full ? ArchiveLabels.fullDetail : ArchiveLabels.scopeDetail)
                    if preview.sample { Text(ArchiveLabels.sample) }
                    ForEach(DurabilityDomainID.allCases, id: \.self) { id in
                        if let count = preview.counts[id] {
                            LabeledContent(ArchiveLabels.title(id), value: count.formatted())
                        }
                    }
                }
                Button(ArchiveLabels.share) { sharing = true }
                    .accessibilityHint(Text(preview.full ? ArchiveLabels.fullDetail : ArchiveLabels.scopeDetail))
                Button(ArchiveLabels.cancel, role: .cancel) { discard() }
            } else {
                Group {
                    Picker(ArchiveLabels.title, selection: $full) {
                        Text(ArchiveLabels.scope).tag(false)
                        Text(ArchiveLabels.full).tag(true)
                    }
                    Section {
                        Text(full ? ArchiveLabels.fullDetail : ArchiveLabels.scopeDetail)
                        if !full {
                            if let accounts {
                                Picker("Account", selection: $accountID) {
                                    Text("All accounts").tag(nil as UUID?)
                                    ForEach(accounts) { account in
                                        Text(account.displayNameWithReference).tag(Optional(account.id))
                                    }
                                }
                            } else if accountsFailed {
                                Button("accounts.reload.failed") { Task { await loadAccounts() } }
                            } else {
                                ProgressView()
                            }
                            Toggle(ArchiveLabels.expense, isOn: $expenses)
                            Toggle(ArchiveLabels.income, isOn: $incomes)
                            Toggle(ArchiveLabels.schedule, isOn: $schedules)
                            Toggle(ArchiveLabels.allDates, isOn: $allDates)
                            if !allDates {
                                DatePicker(ArchiveLabels.start, selection: $start, displayedComponents: .date)
                                DatePicker(ArchiveLabels.end, selection: $end, displayedComponents: .date)
                            }
                        }
                    }
                    Section {
                        SecureField(ArchiveLabels.password, text: $password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Text(ArchiveLabels.secret)
                        if !password.isEmpty && !EncryptedExportCoder.isPasswordAcceptable(password) {
                            Text("archive.password.short").foregroundStyle(ThemeTokens.textSecondary)
                        }
                    }
                    Button(ArchiveLabels.review) { prepare() }
                        .disabled(!EncryptedExportCoder.isPasswordAcceptable(password) ||
                                  (!full && (accounts == nil || (!expenses && !incomes && !schedules) ||
                                    (!allDates && calendar.startOfDay(for: start) > calendar.startOfDay(for: end)))))
                }
                .disabled(preparing != nil)
                if preparing != nil {
                    ProgressView()
                    Button(ArchiveLabels.cancel, role: .cancel) { preparing?.cancel() }
                }
                if let errorMessage { Text(errorMessage) }
            }
        }
        .environment(\.timeZone, calendar.timeZone)
        .navigationTitle(ArchiveLabels.title)
        .sheet(isPresented: $sharing, onDismiss: discard) {
            if let preview { ArchiveActivity(url: preview.url) }
        }
        .task { await loadAccounts() }
        .onDisappear {
            preparing?.cancel()
            if !sharing { discard() }
        }
    }

    private func loadAccounts() async {
        accountsFailed = false
        do { accounts = try await service.availableAccounts() }
        catch { accounts = nil; accountsFailed = true }
    }

    private func prepare() {
        errorMessage = nil
        preparing = Task {
            defer { preparing = nil }
            do {
                let result = try await service.prepareShare(
                    full: full, start: allDates ? nil : start, end: allDates ? nil : end,
                    expenses: expenses, incomes: incomes, schedules: schedules, password: password, accountID: full ? nil : accountID
                )
                if Task.isCancelled { try? FileManager.default.removeItem(at: result.url); return }
                password = ""
                preview = result
            } catch is CancellationError {
                password = ""
            } catch BackupError.noBackupFound {
                errorMessage = ArchiveLabels.empty
            } catch {
                errorMessage = ArchiveLabels.message(error)
            }
        }
    }

    private func discard() {
        password = ""
        if let preview { try? FileManager.default.removeItem(at: preview.url) }
        preview = nil
    }
}

private struct ArchiveActivity: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
