// T3 — UIKit-backed transaction list. SwiftUI's `List(selection:)` can't give BOTH native drag-to-
// multiselect AND row-tap navigation here: the selection binding swallows the row tap so the detail
// screen becomes unreachable (the original "F2" bug, re-confirmed in the iOS 26 simulator). A thin
// `UITableView` wrapper gets the real thing — `allowsMultipleSelectionDuringEditing` plus
// `shouldBeginMultipleSelectionInteractionAt` give the exact two-finger / drag-across-circles gesture
// Mail and Photos use, while a tap in view mode navigates. Cells host the existing SwiftUI
// `TransactionRowView` via `UIHostingConfiguration`, so the ledger, Review and report drill-downs
// share a single presentation for amounts, categories and settlement.
import SwiftUI
import UIKit

struct SelectableTransactionTable: UIViewRepresentable {
    @Environment(\.refresh) private var refresh
    @Environment(\.muscatCategories) private var categoryStyles
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sections: [TransactionSection]
    @Binding var selection: Set<UUID>
    /// Drives `UITableView.setEditing` — Select mode shows the circles and arms the drag-select gesture.
    let isEditing: Bool
    let categoriesById: [UUID: Category]
    /// PE-062 paging anchor: when this row is shown, ask for the next page.
    let lastRowId: UUID?
    let onTapRow: (UUID) -> Void
    let onQuickTag: (UUID) -> Void
    let onDelete: (UUID) -> Void
    let onReachEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITableView {
        let table = UITableView(frame: .zero, style: .plain)
        table.delegate = context.coordinator
        table.allowsSelection = true
        table.allowsMultipleSelectionDuringEditing = true   // multi-select while in Select mode
        table.allowsSelectionDuringEditing = true
        table.backgroundColor = .clear
        table.separatorStyle = .none
        table.sectionHeaderTopPadding = ThemeTokens.spaceMD
        table.sectionHeaderHeight = UITableView.automaticDimension
        table.estimatedSectionHeaderHeight = 44
        let control = UIRefreshControl()
        control.addTarget(context.coordinator, action: #selector(Coordinator.pullToRefresh(_:)), for: .valueChanged)
        table.refreshControl = control
        table.keyboardDismissMode = .onDrag

        let coordinator = context.coordinator
        let dataSource = Coordinator.DataSource(tableView: table) { [weak coordinator] tableView, indexPath, id in
            let cell = tableView.dequeueReusableCell(withIdentifier: Coordinator.cellID, for: indexPath)
            cell.backgroundColor = .clear
            if let coordinator, let row = coordinator.rowsById[id] {
                let category = row.categoryId.flatMap { coordinator.parent.categoriesById[$0] }
                let styles = coordinator.parent.categoryStyles
                cell.contentConfiguration = UIHostingConfiguration {
                    TransactionRowView(row: row, category: category, showsDate: false) { [weak coordinator] in
                        coordinator?.parent.onQuickTag(id)
                    }
                    .environment(\.muscatCategories, styles)
                    .fontDesign(.rounded)
                }
                // Row vertical padding is owned by the SwiftUI row's `.listRowDensity()`; only strip the
                // hosting config's default vertical margin so the two don't stack.
                .margins(.vertical, 0)
            }
            return cell
        }
        dataSource.titleProvider = { [weak coordinator] in coordinator?.sectionTitles[$0] }
        context.coordinator.dataSource = dataSource
        table.register(UITableViewCell.self, forCellReuseIdentifier: Coordinator.cellID)
        return table
    }

    func updateUIView(_ table: UITableView, context: Context) {
        let previous = context.coordinator.rowsById
        let previousStyles = context.coordinator.parent.categoryStyles
        let previousCategories = context.coordinator.parent.categoriesById
        context.coordinator.parent = self
        context.coordinator.index(sections)

        var snapshot = NSDiffableDataSourceSnapshot<String, UUID>()
        for section in sections {
            snapshot.appendSections([section.id])
            snapshot.appendItems(section.rows.map(\.id), toSection: section.id)
        }
        // A corrected entry keeps its UUID. Ask UIKit to rebind its hosted content even
        // when neither the item's position nor its section changed.
        let changes = snapshot.itemIdentifiers.filter { id in
            guard let old = previous[id], let row = context.coordinator.rowsById[id] else { return false }
            if old != row { return true }
            guard let categoryID = row.categoryId else { return false }
            return previousCategories[categoryID] != categoriesById[categoryID] ||
                previousStyles.appearance(for: categoryID) != categoryStyles.appearance(for: categoryID)
        }
        snapshot.reconfigureItems(changes)
        let animate = table.window != nil && !context.coordinator.firstApply && !reduceMotion
        context.coordinator.firstApply = false
        context.coordinator.dataSource?.apply(snapshot, animatingDifferences: animate)

        if table.isEditing != isEditing {
            table.setEditing(isEditing, animated: !reduceMotion)
        }
        context.coordinator.syncSelection(table)
    }

    final class Coordinator: NSObject, UITableViewDelegate {
        static let cellID = "tx.row"

        /// Subclass only to surface the day-section header titles (diffable data sources don't forward
        /// `titleForHeaderInSection`).
        final class DataSource: UITableViewDiffableDataSource<String, UUID> {
            var titleProvider: ((String) -> String?)?
            override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
                let sections = snapshot().sectionIdentifiers
                guard section < sections.count else { return nil }
                return titleProvider?(sections[section])
            }
        }

        var parent: SelectableTransactionTable
        var dataSource: DataSource?
        var rowsById: [UUID: TransactionRow] = [:]
        var sectionTitles: [String: String] = [:]
        var firstApply = true

        init(_ parent: SelectableTransactionTable) { self.parent = parent }

        func index(_ sections: [TransactionSection]) {
            rowsById.removeAll(keepingCapacity: true)
            sectionTitles.removeAll(keepingCapacity: true)
            for section in sections {
                sectionTitles[section.id] = section.title
                for row in section.rows { rowsById[row.id] = row }
            }
        }

        /// Reconcile the table's UIKit selection with the SwiftUI `selection` set (e.g. after Select-All or
        /// a batch action clears it). No-op when the two already agree (the common case after a drag).
        func syncSelection(_ table: UITableView) {
            guard let dataSource else { return }
            guard table.isEditing else {
                table.indexPathsForSelectedRows?.forEach { table.deselectRow(at: $0, animated: false) }
                return
            }
            let onScreen = Set((table.indexPathsForSelectedRows ?? []).compactMap { dataSource.itemIdentifier(for: $0) })
            for id in parent.selection.subtracting(onScreen) {
                if let ip = dataSource.indexPath(for: id) { table.selectRow(at: ip, animated: false, scrollPosition: .none) }
            }
            for id in onScreen.subtracting(parent.selection) {
                if let ip = dataSource.indexPath(for: id) { table.deselectRow(at: ip, animated: false) }
            }
        }

        @objc func pullToRefresh(_ control: UIRefreshControl) {
            Task { @MainActor in
                defer { control.endRefreshing() }
                await parent.refresh?()
            }
        }

        // MARK: UITableViewDelegate

        func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
            guard let header = view as? UITableViewHeaderFooterView,
                  let title = dataSource?.tableView(tableView, titleForHeaderInSection: section) else { return }
            header.contentConfiguration = UIHostingConfiguration {
                Text(title)
                    .font(ThemeTokens.fontTitle3.weight(.semibold))
                    .fontDesign(.rounded)
                    .foregroundStyle(ThemeTokens.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
            .margins(.vertical, ThemeTokens.spaceXS)
            .background { ThemeTokens.backgroundPrimary }
        }

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            guard let id = dataSource?.itemIdentifier(for: indexPath) else { return }
            if tableView.isEditing {
                parent.selection.insert(id)
            } else {
                tableView.deselectRow(at: indexPath, animated: false)
                parent.onTapRow(id)
            }
        }

        func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
            guard tableView.isEditing, let id = dataSource?.itemIdentifier(for: indexPath) else { return }
            parent.selection.remove(id)
        }

        /// Arms the system multi-select interaction — the two-finger pan and the drag-across-circles run
        /// select. This is what gives Mail/Photos-style finger-drag multi-select.
        func tableView(_ tableView: UITableView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
            true
        }

        func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
            guard let id = dataSource?.itemIdentifier(for: indexPath) else { return nil }
            let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
                self?.parent.onDelete(id); done(true)
            }
            delete.image = UIImage(systemName: "trash")
            return UISwipeActionsConfiguration(actions: [delete])
        }

        func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
            if let id = dataSource?.itemIdentifier(for: indexPath), id == parent.lastRowId {
                parent.onReachEnd()
            }
        }
    }
}
