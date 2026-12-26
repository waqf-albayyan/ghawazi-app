import Foundation

/// Snapshot for one destination plus its Inbox. File references are independent of dates and
/// balance status. Bank references can match amounts well outside the card settlement tolerance.
struct StatementCandidateIndex: Sendable {
    private struct Bucket: Hashable, Sendable {
        let day: Double
        let currency: Currency
        let direction: TransactionDirection
    }

    private let accountId: UUID
    private let inboxId: UUID
    private let recorded: Set<String>
    // Share the immutable ledger buffer across indexes. Store only offsets in the buckets.
    private let history: [Transaction]
    private let offsets: [UUID: Int]
    private let byDay: [Bucket: [Int]]
    private let byBankReference: [String: [Int]]

    init(transactions: [Transaction], accountId: UUID, inboxId: UUID) throws {
        self.accountId = accountId
        self.inboxId = inboxId
        var references = Set<String>()
        var positions: [UUID: Int] = [:]
        var days: [Bucket: [Int]] = [:]
        var bank: [String: [Int]] = [:]
        for (position, transaction) in transactions.enumerated() {
            try Task.checkCancellation()
            guard transaction.accountId == accountId || transaction.accountId == inboxId else { continue }
            if transaction.accountId == accountId, let reference = transaction.reference {
                references.insert(reference)
            }
            guard transaction.status.affectsBalance else { continue }
            positions[transaction.id] = position
            let key = Bucket(day: Self.day(transaction.date), currency: transaction.amount.currency,
                             direction: transaction.direction)
            days[key, default: []].append(position)
            if let reference = StatementLedgerMatch.bankReference(in: transaction.rawMessage) {
                bank[reference, default: []].append(position)
            }
        }
        history = transactions
        offsets = positions
        recorded = references
        byBankReference = bank
        byDay = try days.mapValues { rows in
            try Task.checkCancellation()
            return rows.sorted { transactions[$0].amount.amountMinor < transactions[$1].amount.amountMinor }
        }
    }

    func review(_ row: StatementCandidate, reference: String) throws -> StatementReview {
        switch try match(row, reference: reference) {
        case .recorded: return .recorded
        case .possible(let ids):
            return .possible(Set(ids.compactMap { offsets[$0] }.map { StatementMatchEvidence(history[$0]) }))
        }
    }

    private static func day(_ date: Date) -> Double {
        floor(date.timeIntervalSinceReferenceDate / 86_400)
    }

    func match(_ row: StatementCandidate, reference: String) throws -> StatementLedgerMatch {
        try Task.checkCancellation()
        if recorded.contains(reference) { return .recorded }
        let amount = row.amount.amountMinor
        let tolerance = row.direction == .debit && amount > 0 ? max(20, amount / 100) : 0
        let lower = amount - tolerance
        let upper = min(amount, Int64.max - tolerance) + tolerance
        var days = Set<Double>()
        for date in [row.date, row.valueDate].compactMap({ $0 }) {
            for offset in -6...6 { days.insert(Self.day(date) + Double(offset)) }
        }
        var candidates: [Transaction] = []
        if let source = StatementLedgerMatch.bankReference(in: row.rawLine) {
            candidates = (byBankReference[source] ?? []).map { history[$0] }
        }
        for day in days {
            try Task.checkCancellation()
            let key = Bucket(day: day, currency: row.amount.currency, direction: row.direction)
            guard let rows = byDay[key] else { continue }
            var start = 0, end = rows.count
            while start < end {
                let middle = start + (end - start) / 2
                if history[rows[middle]].amount.amountMinor < lower { start = middle + 1 }
                else { end = middle }
            }
            for offset in rows[start...] {
                try Task.checkCancellation()
                let transaction = history[offset]
                if transaction.amount.amountMinor > upper { break }
                candidates.append(transaction)
            }
        }
        // Keep the exact seconds, bank reference, merchant and status rules in one place.
        return StatementLedgerMatch.evaluate(row, rowReference: reference, accountId: accountId,
                                             inboxId: inboxId, transactions: candidates)
    }
}

/// A match can change without changing identity. Keep the reviewed posting details, not raw SMS.
struct StatementMatchEvidence: Hashable, Sendable {
    let id: UUID
    let account: UUID
    let date: Date
    let amount: Money
    let merchant: String?
    let status: TransactionStatus
    let reference: String?

    init(_ transaction: Transaction) {
        id = transaction.id
        account = transaction.accountId
        date = transaction.date
        amount = transaction.amount
        merchant = transaction.merchantName
        status = transaction.status
        reference = transaction.reference
    }
}

enum StatementReview: Equatable, Sendable {
    case recorded
    case possible(Set<StatementMatchEvidence>)

    var possibleMatches: Set<StatementMatchEvidence> {
        if case .possible(let matches) = self { return matches }
        return []
    }
}

/// Positional correspondence is intentional. A repeated file reference still gets its own outcome.
struct StatementImportResult: Sendable, Equatable {
    enum Reason: Sendable, Equatable {
        case invalidRow
        case matchesChanged(Set<StatementMatchEvidence>)
    }

    enum Outcome: Sendable, Equatable {
        case inserted
        case recorded
        case needsReview(Reason)
    }

    let outcomes: [Outcome]
    var insertedCount: Int { outcomes.filter { $0 == .inserted }.count }
    var recordedCount: Int { outcomes.filter { $0 == .recorded }.count }
    var reviewIndices: [Int] {
        outcomes.indices.filter {
            if case .needsReview = outcomes[$0] { return true }
            return false
        }
    }
}
