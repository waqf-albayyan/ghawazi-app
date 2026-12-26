import SwiftUI

struct DashboardEditorView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        DashboardEditorContent(store: env.dashboardLayoutStore)
    }
}

private struct DashboardEditorContent: View {
    @ObservedObject var store: DashboardLayoutStore
    var body: some View {
        editor
            .navigationTitle("Customize dashboard")
            .toolbar { EditButton() }
    }

    private var editor: some View {
        List {
            Section {
                ForEach(store.layout.tileOrder, id: \.self) { tile in
                    row(title: Self.tileName(tile),
                        systemImage: nil,
                        isOn: !store.layout.disabledTiles.contains(tile),
                        isMandatory: false) {
                        store.setTile(tile, enabled: store.layout.disabledTiles.contains(tile))
                    }
                }
                .onMove { store.moveTiles(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("Home cards")
            } footer: {
                Text("Drag to reorder. Turn a card off to hide it from Home.")
            }

            Section {
                ForEach(store.layout.tabOrder, id: \.self) { tab in
                    row(title: Self.tabName(tab),
                        systemImage: Self.tabIcon(tab),
                        isOn: store.layout.enabledTabs.contains(tab),
                        isMandatory: DashboardLayout.mandatoryTabs.contains(tab)) {
                        store.setTab(tab, enabled: store.layout.disabledTabs.contains(tab))
                    }
                }
                .onMove { store.moveTabs(fromOffsets: $0, toOffset: $1) }
            } header: {
                Text("Tabs")
            } footer: {
                Text("Home and Settings always stay available.")
            }

            Section {
                Button("Reset to default layout") {
                    store.reset()
                }
            }
        }
        .muscatPage()
    }

    /// One reorderable row with a tap-to-toggle enabled control (a plain button rather than a Toggle, so
    /// it coexists cleanly with drag-reorder and reads correctly in RTL). Mandatory rows show a lock.
    @ViewBuilder
    private func row(title: String, systemImage: String?, isOn: Bool, isMandatory: Bool,
                     toggle: @escaping () -> Void) -> some View {
        if isMandatory {
            HStack {
                if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
                Spacer()
                Image(systemName: "lock.fill")
                    .foregroundStyle(ThemeTokens.textSecondary)
                    .accessibilityLabel("Always on")
            }
        } else {
            Button(action: toggle) {
                HStack {
                    if let systemImage { Label(title, systemImage: systemImage) } else { Text(title) }
                    Spacer()
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isOn ? ThemeTokens.brand : ThemeTokens.textSecondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(title) + Text(", ") + (isOn ? Text("Shown") : Text("Hidden")))
            .accessibilityAddTraits(isOn ? .isSelected : [])
        }
    }

    // MARK: - Labels

    static func tileName(_ tile: HomeTile) -> String {
        switch tile {
        case .whatsLeft:   return String(localized: "Left this period")
        case .balance:     return String(localized: "Balance")
        case .today:       return String(localized: "Spent today")
        case .owed:        return String(localized: "What I owe")
        case .upcoming:    return String(localized: "Upcoming bills")
        case .safeToSpend: return String(localized: "Safe to spend")
        case .keyMetrics:  return String(localized: "Key metrics")
        case .insights:    return String(localized: "Insights")
        case .reviewQueue: return String(localized: "Review queue")
        }
    }

    static func tabName(_ tab: NavDestination) -> String {
        switch tab {
        case .home:         return String(localized: "Home")
        case .transactions: return String(localized: "Transactions")
        case .reports:      return String(localized: "Reports")
        case .accounts:     return String(localized: "Accounts")
        case .settings:     return String(localized: "Settings")
        }
    }

    static func tabIcon(_ tab: NavDestination) -> String {
        switch tab {
        case .home:         return "house"
        case .transactions: return "list.bullet"
        case .reports:      return "chart.bar"
        case .accounts:     return "creditcard"
        case .settings:     return "gearshape"
        }
    }
}

#Preview {
    let env = AppEnvironment.preview()
    return NavigationStack { DashboardEditorView() }
        .environmentObject(env)
        .environmentObject(env.featureFlags)
}
