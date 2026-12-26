import Foundation

/// Rendering choices only. Changing the featured metric never rewrites a saved dashboard.
enum HomePresentation {
    static func tiles(_ enabled: [HomeTile], hero: HeroMetric) -> [HomeTile] {
        guard hero == .spentToday, enabled.contains(.balance) else { return enabled }
        return enabled.filter { $0 != .today }
    }

    enum Group: Equatable {
        case single(HomeTile)
        case commitments(owedFirst: Bool)
    }

    static func groups(_ tiles: [HomeTile], owes: Bool, bills: Bool) -> [Group] {
        var items: [Group] = []
        var remaining = tiles[...]
        while let current = remaining.popFirst() {
            if owes, bills, let next = remaining.first,
               (current == .owed && next == .upcoming || current == .upcoming && next == .owed) {
                items.append(.commitments(owedFirst: current == .owed))
                remaining.removeFirst()
            } else {
                items.append(.single(current))
            }
        }
        return items
    }

    /// Keep the detail payload, raw message and notes out of the preview.
    struct Purchase: Identifiable {
        let row: TransactionRow
        let categoryIDs: Set<UUID>
        var id: UUID { row.id }

        init(row: TransactionRow, source: Transaction, parents: [UUID: UUID]) {
            self.row = row
            categoryIDs = Self.categoryIDs(source, parents: parents)
        }

        static func categoryIDs(_ tx: Transaction, parents: [UUID: UUID]) -> Set<UUID> {
            var ids = Set(tx.splits?.compactMap(\.categoryId) ?? [])
            if let id = tx.categoryId { ids.insert(id) }
            return ids.union(ids.compactMap { parents[$0] })
        }
    }

    struct Privacy: Equatable {
        var hidden: Set<UUID>
        var locked: Set<UUID>
        var concealed: Bool

        func allows(account: UUID, categories: Set<UUID>) -> Bool {
            !concealed && !hidden.contains(account) && locked.isDisjoint(with: categories)
        }

        func visible(_ purchases: [Purchase]) -> [Purchase] {
            guard !concealed else { return [] }
            return Array(purchases.lazy.filter {
                allows(account: $0.row.accountId, categories: $0.categoryIDs)
            }.prefix(3))
        }
    }

    /// Receives exactly the eligible movements used by the daily total, off the main thread.
    static func purchases(_ today: [Transaction], accounts: [Account], categories: [Category]) -> [Purchase] {
        guard !today.isEmpty else { return [] }
        let accountIDs = Set(accounts.map(\.id))
        let parents = Dictionary(categories.compactMap { c in c.parentId.map { (c.id, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        let sorted = today.filter { accountIDs.contains($0.accountId) }.sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString > $1.id.uuidString
        }
        let rows = TransactionListViewModel.makeRows(transactions: sorted.map { transaction in
            var redacted = transaction
            redacted.note = nil
            return redacted
        }, accounts: accounts)
        return zip(rows, sorted).map { Purchase(row: $0, source: $1, parents: parents) }
    }
}
