// Tasks 77 / 82 / 84 — compilable Settings destination stubs + the in-app bill-split sheet.
//
// These are the UI surfaces the SettingsView sharedEdit links to. The bill-split view is fully
// functional (pure on-device math); the Wallet and Calendar rows explain the feature and expose the
// action that goes live once the corresponding capability (PassKit cert / EventKit usage string) is
// enabled. Brand = flat deep Omani green via ThemeTokens; all copy via String(localized:).
import SwiftUI
#if canImport(EventKit)
import EventKit
#endif

// MARK: - Task 82 — Bill split (free, offline, manual)

struct BillSplitView: View {
    let currency: Currency

    @State private var amountText: String = ""
    @State private var people: Int = 2
    @State private var tipPercent: Int = 0

    private let calc = BillSplitCalculator()

    private var total: Money? {
        try? Money(decimalString: amountText, currency: currency)
    }

    private var result: (grandTotal: Money, shares: [Money])? {
        guard let total, people > 0 else { return nil }
        return calc.splitWithTip(total: total, count: people, tipPercent: tipPercent)
    }

    var body: some View {
        Form {
            Section(String(localized: "Bill")) {
                TextField(String(localized: "Amount"), text: $amountText)
                    .keyboardType(.decimalPad)
                    .numericFieldAlignment()
                Stepper("\(String(format: String(localized: "Split between %d"), people)) ",
                        value: $people, in: 1...50)
                Stepper("\(String(localized: "Tip")): \(tipPercent)%", value: $tipPercent, in: 0...100, step: 5)
            }
            if let result {
                Section(String(localized: "Each person pays")) {
                    ForEach(Array(result.shares.enumerated()), id: \.offset) { index, share in
                        HStack {
                            Text(String(format: String(localized: "Person %d"), index + 1))
                                .foregroundStyle(ThemeTokens.textSecondary)
                            Spacer()
                            // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                            CurrencyAmount(share, symbolHeight: 15)
                                .font(ThemeTokens.fontBodyMedium)
                                .foregroundStyle(ThemeTokens.brand)
                        }
                    }
                    HStack {
                        Text(String(localized: "Total with tip"))
                        Spacer()
                        // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                        CurrencyAmount(result.grandTotal, symbolHeight: 15).font(ThemeTokens.fontBodyMedium)
                    }
                }
            }
        }
        .navigationTitle(String(localized: "Split bill"))
        .keyboardDismissToolbar()
    }
}

// MARK: - Task 77 — Wallet balance pass (stub destination — ST-07)
//
// No live navigation links to this view anywhere in the app (SettingsHubView removed its row; grepped
// for `WalletPassSettingsRow(` repo-wide and found no other call site). The type is kept only so it
// still compiles for whichever future PassKit-signing work resurrects it; its body is emptied so that,
// even if something links to it by mistake before that work lands, it never shows the user an
// advertised-but-undelivered "coming soon" promise.
struct WalletPassSettingsRow: View {
    var body: some View {
        EmptyView()
    }
}

// MARK: - Task 84 / S19 — Calendar sync (functional: writes bill due dates to the Calendar)

struct CalendarSyncSettingsRow: View {
    /// Active recurring items (bills + income) passed from Settings; only debit items become reminders.
    let items: [RecurringItem]

    @State private var state: SyncState = .idle

    private enum SyncState: Equatable { case idle, syncing, synced(Int), denied, failed }

    /// Pure mapping: only ACTIVE debit recurring items become calendar sources (credit items such as
    /// salary never reach the calendar). Each maps via `nextDueDate`. Extracted as a static helper so it
    /// is unit-testable without a SwiftUI View.
    static func sources(from items: [RecurringItem]) -> [CalendarSyncSource] {
        items
            .filter { $0.isActive && $0.direction == .debit }
            .map { CalendarSyncSource(id: $0.id, title: $0.name, amount: $0.amount, dueDate: $0.nextDueDate) }
    }

    private var sources: [CalendarSyncSource] { Self.sources(from: items) }

    var body: some View {
        Form {
            Section {
                Label(String(localized: "Sync bills to Calendar"), systemImage: "calendar.badge.plus")
                    .foregroundStyle(ThemeTokens.brand)
                Text(String(localized: "calendar.sync.explainer"))
                    .font(ThemeTokens.fontFootnote)
                    .foregroundStyle(ThemeTokens.textSecondary)
            }

            Section {
                Button {
                    Task { await runSync() }
                } label: {
                    HStack {
                        Text(String(localized: "calendar.sync.action"))
                        if state == .syncing {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(state == .syncing || sources.isEmpty)
            } footer: {
                statusText
            }
        }
        .navigationTitle(String(localized: "Sync bills to Calendar"))
    }

    @ViewBuilder
    private var statusText: some View {
        switch state {
        case .idle:
            if sources.isEmpty {
                Text(String(localized: "calendar.sync.empty"))
                    .foregroundStyle(ThemeTokens.textSecondary)
            } else {
                EmptyView()
            }
        case .syncing:
            EmptyView()
        case .synced(let count):
            Text(String(format: String(localized: "calendar.sync.success"), count))
                .foregroundStyle(ThemeTokens.brand)
        case .denied:
            Text(String(localized: "calendar.sync.denied"))
                .foregroundStyle(ThemeTokens.warningText)
        case .failed:
            Text(String(localized: "calendar.sync.failed"))
                .foregroundStyle(ThemeTokens.warningText)
        }
    }

    private func runSync() async {
        state = .syncing
        #if canImport(EventKit)
        let service = CalendarSyncService(writer: EventKitCalendarWriter())
        do {
            let count = try await service.sync(sources: sources)
            state = .synced(count)
        } catch CalendarSyncError.accessDenied {
            state = .denied
        } catch {
            state = .failed
        }
        #else
        state = .failed
        #endif
    }
}
