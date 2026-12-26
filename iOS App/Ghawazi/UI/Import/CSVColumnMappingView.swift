// Confirm/override which CSV column holds each field — for foreign-app exports Ghawazi can't auto-map.
import SwiftUI

/// A small sheet that lets the user point each Ghawazi field at the right CSV column when auto-detection
/// can't (v0.13.7). It is seeded with the auto-detected `CSVColumnLayout`, so the common case is just a
/// confirmation; ambiguous foreign-app headers get fixed here. Producing a preview routes back through the
/// same `ImportPreviewView` as the auto path.
struct CSVColumnMappingView: View {
    private let csvText: String
    private let account: Account
    private let importer: CSVImporter
    private let onConfirm: (CSVImportPreview) -> Void

    @State private var layout: CSVColumnLayout
    @State private var errorMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(csvText: String, account: Account, importer: CSVImporter,
         layout: CSVColumnLayout, onConfirm: @escaping (CSVImportPreview) -> Void) {
        self.csvText = csvText
        self.account = account
        self.importer = importer
        self.onConfirm = onConfirm
        _layout = State(initialValue: layout)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(CSVColumnRole.allCases) { role in
                        Picker(role.label, selection: roleBinding(role)) {
                            Text("None").tag(Int?.none)
                            ForEach(Array(layout.headers.enumerated()), id: \.offset) { index, name in
                                Text(name.isEmpty ? String(localized: "Column \(index + 1)") : name).tag(Int?.some(index))
                            }
                        }
                    }
                } header: {
                    Text("Map your columns")
                } footer: {
                    Text("Pick which column holds each field. A date and an amount — or separate debit and credit columns — are required. Use Debit/Credit amount for exports like YNAB (Outflow/Inflow).")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(ThemeTokens.fontFootnote)
                            .foregroundStyle(ThemeTokens.warningText)
                    }
                }
            }
            .navigationTitle("Map columns")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Use mapping", action: confirm).disabled(!layout.isMappable)
                }
            }
        }
    }

    private func roleBinding(_ role: CSVColumnRole) -> Binding<Int?> {
        Binding(get: { layout.column(for: role) }, set: { layout.assign(role, to: $0) })
    }

    private func confirm() {
        do {
            let preview = try importer.makePreview(csvText: csvText, account: account, layout: layout)
            onConfirm(preview)
            dismiss()
        } catch let error as CSVImporter.ImportError {
            // UI3B-09: give the actual reason instead of always blaming date/amount.
            errorMessage = message(for: error)
        } catch {
            errorMessage = String(localized: "Couldn't read the file with this mapping.")
        }
    }

    private func message(for error: CSVImporter.ImportError) -> String {
        switch error {
        case .emptyFile:
            return String(localized: "This file has no rows.")
        case .missingColumns(let columns):
            return String(localized: "Couldn't find the \(columns.joined(separator: " and ")) column. Assign it above and try again.")
        }
    }
}
