// Reusable batch-import review: shows each row's fate, then commits only on explicit confirm.
import SwiftUI

/// Source-agnostic presentation model for a batch about to be imported. CSV builds one today
/// (`init(csv:)`); statement/email intake (later stages) can build the same shape, so every bulk
/// intake path shares one review screen and one confirm gesture. Keeping this free of the importer
/// types also keeps the view trivially previewable and unit-testable.
struct ImportPreview {

    /// What will happen to one source row when the user confirms.
    enum Status: Equatable {
        case willImport
        case duplicate
        case invalid(String)   // carries a short, user-facing reason
    }

    /// One reviewable row, in source order.
    struct Item: Identifiable, Equatable {
        let id: Int
        let title: String        // merchant for valid rows; the raw line otherwise
        let subtitle: String?    // signed amount · date for valid rows
        let status: Status
    }

    let sourceName: String       // e.g. "CSV" — names the batch in the title/summary
    let items: [Item]

    var importCount: Int { items.filter { $0.status == .willImport }.count }
    var duplicateCount: Int { items.filter { $0.status == .duplicate }.count }
    var invalidCount: Int {
        items.filter { if case .invalid = $0.status { return true } else { return false } }.count
    }
}

extension ImportPreview {
    /// Build the review model from a `CSVImporter` classification. The counts and order map 1:1, so
    /// what the user sees here is exactly what `CSVImporter.commit` will write — the trust guarantee.
    init(csv: CSVImportPreview, sourceName: String = "CSV") {
        self.init(
            sourceName: sourceName,
            items: csv.rows.map { row in
                switch row.status {
                case .valid:
                    return Item(
                        id: row.id,
                        title: row.transaction?.merchantName ?? "—",
                        subtitle: row.transaction.map(Self.subtitle(for:)),
                        status: .willImport
                    )
                case .duplicate:
                    return Item(id: row.id, title: row.rawLine, subtitle: nil, status: .duplicate)
                case .invalid(let reason):
                    return Item(id: row.id, title: row.rawLine, subtitle: nil, status: .invalid(reason))
                }
            }
        )
    }

    /// "+OMR 12.500 · 1 Jun 2026" — direction-signed amount and the parsed date (S14-4 display calendar).
    private static func subtitle(for transaction: Transaction) -> String {
        let sign = transaction.displaySignPrefix
        let amount = sign + transaction.amount.displayString(showCode: true)
        let date = DisplayDate.abbreviated(transaction.date, preference: FeatureFlags.persistedCalendar())
        return "\(amount) · \(date)"
    }
}

/// The shared "review then confirm" screen. It renders an `ImportPreview` and owns the confirm
/// interaction (busy state + inline error); the host supplies `confirm` (the actual commit) and an
/// optional `cancel`. Deliberately *not* wrapped in its own `NavigationStack` so it can be pushed
/// into the caller's stack and inherit the nav bar.
struct ImportPreviewView: View {
    let preview: ImportPreview
    var confirm: () async throws -> Void
    var cancel: (() -> Void)?

    @State private var isBusy = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            Section {
                summaryRow
            }

            Section("Rows") {
                ForEach(preview.items) { item in
                    row(item)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(ThemeTokens.fontFootnote)
                        .foregroundStyle(ThemeTokens.warningText)
                }
            }
        }
        .muscatPage()
        .navigationTitle("Review \(preview.sourceName)")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let cancel {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }.disabled(isBusy)
                }
            }
        }
        .safeAreaInset(edge: .bottom) { confirmBar }
    }

    private var summaryRow: some View {
        HStack(spacing: ThemeTokens.spaceMD) {
            tally("\(preview.importCount)", String(localized: "Import"), ThemeTokens.semanticCredit)
            if preview.duplicateCount > 0 {
                tally("\(preview.duplicateCount)", String(localized: "Duplicate"), ThemeTokens.textSecondary)
            }
            if preview.invalidCount > 0 {
                tally("\(preview.invalidCount)", String(localized: "Skipped"), ThemeTokens.warningText)
            }
            Spacer()
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }

    private func tally(_ value: String, _ label: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(ThemeTokens.fontTitle3)
                .foregroundStyle(color)
            Text(label)
                .font(ThemeTokens.fontCaption)
                .foregroundStyle(ThemeTokens.textSecondary)
        }
    }

    private func row(_ item: ImportPreview.Item) -> some View {
        HStack(spacing: ThemeTokens.spaceSM) {
            statusIcon(item.status)
            VStack(alignment: .leading, spacing: ThemeTokens.spaceXS) {
                Text(item.title)
                    .font(ThemeTokens.fontSubheadline)
                    .foregroundStyle(item.status == .willImport ? ThemeTokens.textPrimary : ThemeTokens.textSecondary)
                    .lineLimit(1)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.textSecondary)
                }
                if case .invalid(let reason) = item.status {
                    Text(reason)
                        .font(ThemeTokens.fontCaption)
                        .foregroundStyle(ThemeTokens.warningText)
                }
            }
        }
    }

    private func statusIcon(_ status: ImportPreview.Status) -> some View {
        let symbol: String
        let color: Color
        switch status {
        case .willImport: symbol = "checkmark.circle.fill"; color = ThemeTokens.semanticCredit
        case .duplicate:  symbol = "doc.on.doc";            color = ThemeTokens.textSecondary
        case .invalid:    symbol = "exclamationmark.triangle.fill"; color = ThemeTokens.semanticWarning
        }
        return Image(systemName: symbol).foregroundStyle(color)
    }

    private var confirmBar: some View {
        Button(action: runConfirm) {
            Text(confirmTitle).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(preview.importCount == 0 || isBusy)
        .padding(ThemeTokens.spaceMD)
        .background(.bar)
    }

    private var confirmTitle: String {
        guard preview.importCount > 0 else { return String(localized: "Nothing to import") }
        return String(localized: "Import \(preview.importCount) transactions")
    }

    private func runConfirm() {
        isBusy = true
        errorMessage = nil
        Task {
            defer { isBusy = false }
            do {
                try await confirm()
            } catch {
                errorMessage = String(localized: "Couldn't save the imported transactions.")
            }
        }
    }
}

// MARK: - Preview

#Preview {
    let csv = """
    Date,Amount,Type,Merchant
    2026-06-01,12.500,debit,Lulu Hypermarket
    2026-06-01,12.500,debit,Lulu Hypermarket
    2026-06-02,abc,debit,Broken Row
    2026-06-03,450.000,credit,Employer
    """
    let account = SampleData.accounts[0]
    let preview = try! CSVImporter().makePreview(csvText: csv, account: account)
    return NavigationStack {
        ImportPreviewView(
            preview: ImportPreview(csv: preview),
            confirm: {},
            cancel: {}
        )
    }
}
