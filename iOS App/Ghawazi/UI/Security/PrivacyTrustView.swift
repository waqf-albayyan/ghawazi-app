// Privacy & trust hub (Tasks 103–107). One Settings destination that gathers the data/privacy/trust
// controls: hidden accounts (104), per-category privacy locks (106), the full local export (105), the
// what-leaves-my-phone ledger (107), and the decoy/duress PIN (103). Report-a-wrong-parse (101) lives
// on the transaction detail row; exclude-from-reports (102) lives on the transaction edit screen.
import SwiftUI
import UniformTypeIdentifiers

struct PrivacyTrustView: View {
    @ObservedObject var hiddenAccounts: HiddenAccountStore
    @ObservedObject var categoryLocks: CategoryPrivacyLockStore
    let pinService: DuressPINService
    let egressLedger: DataEgressLedger
    let exportService: LocalDataExportService
    let accounts: [Account]
    let categories: [Category]

    @State private var exportDocument: PlainDataDocument?
    @State private var showExporter = false
    @State private var exportError = false
    // OPT-153 / SEC-061 — the full export carries raw bank-message text, so the app-facing artifact must
    // be the ENCRYPTED one. The export stays gated until this passphrase is non-empty.
    @State private var exportPassphrase = ""
    /// E-15 — confirm-passphrase field. There is no "forgot passphrase" recovery for this export (the
    /// footer says so), so a single typo when setting it would permanently lock the user out of their own
    /// backup; requiring it twice catches that before the file is ever written.
    @State private var exportPassphraseConfirm = ""
    /// E-14 — surfaced when `.fileExporter`'s completion is `.failure` (previously silently dropped, so
    /// the user believed a save that never happened had succeeded).
    @State private var exportSaveError = false

    var body: some View {
        Form {
            // 104 — hide sensitive accounts
            Section {
                if accounts.isEmpty {
                    Text("No accounts yet.")
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(accounts) { account in
                        Toggle(account.name, isOn: hiddenBinding(account.id))
                    }
                }
            } header: {
                Text("Hidden accounts")
            } footer: {
                Text("Hidden accounts and their transactions are kept out of your home screen, lists, and reports until you reveal them. This hides them from view; it doesn't delete anything.")
            }

            // 106 — per-category privacy lock
            Section {
                if categories.isEmpty {
                    Text("No categories yet.")
                        .foregroundStyle(ThemeTokens.textSecondary)
                } else {
                    ForEach(categories) { category in
                        Toggle(category.localizedName(), isOn: lockBinding(category.id))
                    }
                }
            } header: {
                Text("Private categories")
            } footer: {
                Text("Transactions in a locked category are blurred in lists and need Face ID, Touch ID, or your passcode to reveal.")
            }

            // 103 — decoy / duress PIN
            Section {
                NavigationLink {
                    DuressPINSetupView(service: pinService)
                } label: {
                    LabeledContent("PIN & decoy",
                                   value: pinService.isDuressSet
                                   ? String(localized: "On")
                                   : (pinService.isPINSet ? String(localized: "PIN set") : ""))
                }
            } footer: {
                Text("Set an unlock PIN, and optionally a separate decoy PIN that opens a safe, empty view if someone forces you to unlock the app.")
            }

            // 107 — what leaves my phone
            Section {
                NavigationLink {
                    WhatLeavesMyPhoneView(ledger: egressLedger)
                } label: {
                    LabeledContent("What leaves my phone",
                                   value: egressLedger.isEmpty ? String(localized: "privacy.log.empty") : "")
                }
            } footer: {
                Text("privacy.log.history")
            }

            // 105 — full local export (SEC-061: encrypted by default)
            Section {
                SecureField(String(localized: "privacy.export.passphrase.field", defaultValue: "Passphrase"),
                            text: $exportPassphrase)
                    .textContentType(.newPassword)
                // E-15 — confirm field: no recovery exists for this export, so a single typo setting the
                // passphrase would permanently lock the user out of their own backup.
                SecureField(String(localized: "export.passphrase.confirm.field", defaultValue: "Confirm passphrase"),
                            text: $exportPassphraseConfirm)
                    .textContentType(.newPassword)
                Button("Export all my data") { runExport() }
                    .disabled(!EncryptedExportCoder.isPasswordAcceptable(exportPassphrase))
                // SEC-24 — `EncryptedExportCoder.encrypt` rejects passphrases under 8 characters; surface
                // that up front so a too-short passphrase can't silently fail the export.
                if !exportPassphrase.isEmpty && !EncryptedExportCoder.isPasswordAcceptable(exportPassphrase) {
                    // D-13 — was a raw English literal; the comp twin of this screen already used
                    // `String(localized:)` and the key already exists in both `.strings` files.
                    let tooShortMessage = String(localized: "export.options.passphrase.tooShort", defaultValue: "Use at least 8 characters.")
                    Text(tooShortMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.warningText)
                        // A11Y: color alone marks this as a validation error for VoiceOver. Never leaks
                        // the passphrase itself -- this is a fixed, already-visible copy string.
                        .accessibilityLabel(String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(tooShortMessage)"))
                }
                // E-15 — inline mismatch error, shown only once the confirm field has content so it doesn't
                // flash red while the user is still typing the first field.
                if !exportPassphraseConfirm.isEmpty && exportPassphrase != exportPassphraseConfirm {
                    let mismatchMessage = String(localized: "export.passphrase.mismatch", defaultValue: "The passphrases don't match.")
                    Text(mismatchMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.semanticDebit)
                        .accessibilityLabel(String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(mismatchMessage)"))
                }
                if exportError {
                    let buildFailedMessage = String(localized: "Couldn't build the export. Try again.")
                    Text(buildFailedMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.semanticDebit)
                        .accessibilityLabel(String(localized: "a11y.form.errorPrefix", defaultValue: "Error: \(buildFailedMessage)"))
                }
            } header: {
                Text("Your data")
            } footer: {
                Text("Save a complete copy of everything Ghawazi holds — accounts, transactions (including the original bank messages), and your privacy log. Because it contains your raw bank messages, the file is encrypted with this passphrase; you'll need it to open the file, and Ghawazi can't recover it for you.")
            }
        }
        .navigationTitle("Privacy & trust")
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .data,
            defaultFilename: "ghawazi-full-export.ghwx"
        ) { result in
            switch result {
            case .success:
                // The user themselves exported a file — record it in the ledger (107).
                egressLedger.record(.userExport, detail: String(localized: "Full data export"),
                                    destination: String(localized: "A location you chose"))
            case .failure:
                // E-14 — previously dropped entirely: the user believed a save that never happened had
                // succeeded, with no indication their data was never written anywhere.
                exportSaveError = true
            }
            exportDocument = nil
        }
        .alert(
            String(localized: "export.saveFailed.title", defaultValue: "Couldn't save"),
            isPresented: $exportSaveError
        ) {
            Button(String(localized: "OK", defaultValue: "OK"), role: .cancel) {}
        } message: {
            Text(String(localized: "export.saveFailed",
                         defaultValue: "The file couldn't be saved to that location. Your data is unchanged — try a different folder."))
        }
    }

    private func hiddenBinding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { hiddenAccounts.isHidden(id) },
                set: { hiddenAccounts.setHidden($0, accountId: id) })
    }

    private func lockBinding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { categoryLocks.isLocked(id) },
                set: { categoryLocks.setLocked($0, categoryId: id) })
    }

    private func runExport() {
        exportError = false
        let passphrase = exportPassphrase
        // E-15 — refuse on the existing too-short gate AND on a passphrase/confirm mismatch: there is no
        // recovery for this export (see the footer), so a typo here would permanently lock the user out.
        guard EncryptedExportCoder.isPasswordAcceptable(passphrase), passphrase == exportPassphraseConfirm else {
            exportError = true
            return
        }
        Task {
            do {
                // OPT-153 / SEC-061 — encrypted artifact, never the plaintext exportData().
                let data = try await exportService.exportEncryptedData(password: passphrase)
                // E-15 — self-check: decrypt + decode the artifact we just built with the SAME passphrase
                // BEFORE handing it to the user, so a crypto/encoding regression never ships a file that
                // looks saved but can never actually be restored. (`LocalDataExportService`'s artifact is
                // the full-export CSV bundle, not the portable `ExportBundle` JSON `BackupService
                // .verifyEncryptedData` targets, so the check mirrors that same decrypt-then-decode
                // discipline against the correct format via `CSVBackupBundle`, which now also understands
                // this marker — see D-03.)
                _ = try CSVBackupBundle.decode(EncryptedExportCoder.decrypt(data, password: passphrase))
                exportDocument = PlainDataDocument(data: data)
                showExporter = true
            } catch {
                exportError = true
            }
        }
    }
}

/// Minimal `FileDocument` wrapper so the full export can ride SwiftUI's `.fileExporter`.
/// SEC-061: the payload is an encrypted envelope (binary), exported as `.data`.
struct PlainDataDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
