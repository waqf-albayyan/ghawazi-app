// On-device liability persistence and payment lifecycle. Keep the legacy array format
// for account references and archives. Only publish revisions accepted by the store.
import Foundation

@MainActor
public final class LiabilityStore: ObservableObject {

    @Published public private(set) var liabilities: [Liability]

    private var slot: DefaultsJSON.Slot<[Liability]>
    private var pending: DefaultsJSON.Slot<PendingPayment>
    nonisolated static let storageKey = "ghawazi.liabilities"
    nonisolated static let paymentKey = "ghawazi.liabilities.pendingPayment"

    public init(defaults: UserDefaults = .standard) {
        let slot = Self.open(defaults)
        self.slot = slot
        self.pending = DefaultsJSON.Slot(Self.paymentKey, in: defaults)
        self.liabilities = slot.value ?? []
    }

    nonisolated private static func open(_ defaults: UserDefaults) -> DefaultsJSON.Slot<[Liability]> {
        DefaultsJSON.Slot(storageKey, in: defaults, validate: DefaultsJSON.unique)
    }

    var hasPendingPayment: Bool { pending.value != nil }

    @discardableResult
    func retryLoad() -> Bool {
        guard slot.reload(), pending.reload() else { return false }
        liabilities = slot.value ?? []
        return true
    }

    private func requireCurrent() throws {
        try slot.requireCurrent()
        try pending.requireCurrent()
        guard !hasPendingPayment else { throw TransactionStoreError.stalePosting }
    }

    private func replace(_ next: [Liability]) throws {
        do {
            try requireCurrent()
            try slot.replace(next, reportFailure: false)
            liabilities = next
        } catch {
            if error is TransactionStoreError { throw error }
            throw DefaultsJSON.report(error, key: Self.storageKey)
        }
    }

    private func persist(_ next: [Liability]) -> Bool {
        do {
            try replace(next)
            return true
        } catch {
            return false
        }
    }

    // MARK: - CRUD

    @discardableResult
    public func upsert(_ liability: Liability) -> Bool {
        var next = liabilities
        if let idx = next.firstIndex(where: { $0.id == liability.id }) {
            next[idx] = liability
        } else {
            next.insert(liability, at: 0)
        }
        return persist(next)
    }

    @discardableResult
    public func remove(_ liability: Liability) -> Bool {
        guard liabilities.contains(liability) else { return false }
        return persist(liabilities.filter { $0.id != liability.id })
    }

    @discardableResult
    public func removeAll() -> Bool {
        persist([])
    }

    // MARK: - DATA-001 durability adapter

    public func exportPayload() throws -> Data {
        try requireCurrent()
        let values = liabilities.sorted { $0.id.uuidString < $1.id.uuidString }
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<[Liability]>
        do {
            decoded = try DefaultsJSON.decodePayload([Liability].self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.liabilities)
        }
        guard decoded.recordCount == decoded.value.count else {
            throw DurabilityArchiveError.invalidPayload(.liabilities)
        }
        try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .liabilities)
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        try replace(DefaultsJSON.decodePayload([Liability].self, from: payload).value)
    }

    // MARK: - Payment lifecycle (the NF-035 engine)

    /// The outcome of logging a payment, returned so a caller can surface a confirmation
    /// ("settled!"), record an audit note, or trigger a reconcile against the linked account.
    public struct PaymentResult: Hashable, Sendable {
        public let liabilityId: UUID
        /// The amount actually applied (clamped to the remaining balance — never overpays into credit).
        public let applied: Money
        /// The remaining balance after the payment.
        public let remaining: Money
        /// True when this payment drove the balance to zero and the liability auto-settled.
        public let didSettle: Bool
    }

    public enum PaymentError: Error, Equatable, Sendable {
        case unknownLiability
        case currencyMismatch
        case nonPositiveAmount
        case alreadySettled
    }

    /// Local-only adjustment. The payment sheet also needs a matching account debit.
    @discardableResult
    public func logPayment(of amount: Money, on liabilityId: UUID) throws -> PaymentResult {
        guard let idx = liabilities.firstIndex(where: { $0.id == liabilityId }) else {
            throw PaymentError.unknownLiability
        }
        var next = liabilities
        let result = try Self.apply(amount, to: &next[idx])
        try replace(next)
        return result
    }

    private static func apply(_ amount: Money, to debt: inout Liability) throws -> PaymentResult {
        guard amount.amountMinor > 0 else { throw PaymentError.nonPositiveAmount }
        let remaining = debt.remainingAmount
        guard remaining.currency == amount.currency else { throw PaymentError.currencyMismatch }
        guard !debt.isSettled, remaining.amountMinor > 0 else { throw PaymentError.alreadySettled }

        let applied = Money(amountMinor: min(amount.amountMinor, remaining.amountMinor), currency: remaining.currency)
        let before = debt.remainingInstallments
        debt.remainingAmount = Money(amountMinor: remaining.amountMinor - applied.amountMinor, currency: remaining.currency)
        if let before, let after = debt.remainingInstallments, before > after, let due = debt.dueDate {
            debt.dueDate = after == 0 ? nil :
                ReportingService.reportCalendar.date(byAdding: .month, value: before - after, to: due)
        }
        debt.isSettled = debt.remainingAmount.amountMinor == 0
        return PaymentResult(liabilityId: debt.id, applied: applied, remaining: debt.remainingAmount,
                             didSettle: debt.isSettled)
    }

    /// Mark a liability settled outright (e.g. paid off elsewhere / written off) without computing a
    /// payment delta. Keeps the record for history. No-op if already settled or unknown.
    @discardableResult
    public func settle(_ liabilityId: UUID) -> Bool {
        guard let idx = liabilities.firstIndex(where: { $0.id == liabilityId }),
              !liabilities[idx].isSettled else { return false }
        var next = liabilities
        next[idx].isSettled = true
        return persist(next)
    }

    /// Reopen a settled liability with a new remaining balance (e.g. a card that incurred new
    /// charges after being cleared). Additive correction path; no-op if the id is unknown.
    @discardableResult
    public func reopen(_ liabilityId: UUID, remaining: Money) -> Bool {
        guard let idx = liabilities.firstIndex(where: { $0.id == liabilityId }) else { return false }
        guard remaining.currency == liabilities[idx].remainingAmount.currency else { return false }
        // Floor at zero: a negative remaining balance would owe a negative amount and never settle,
        // corrupting "what I owe" totals. Clamp so the reopened balance is always >= 0.
        let flooredMinor = max(remaining.amountMinor, 0)
        var next = liabilities
        next[idx].remainingAmount = Money(amountMinor: flooredMinor, currency: remaining.currency)
        next[idx].isSettled = (flooredMinor == 0)
        return persist(next)
    }

    // MARK: - Queries

    /// Liabilities still owed (not settled) — the set the "what I owe" surfaces consume.
    public var unsettled: [Liability] {
        LiabilityCalculator.unsettled(liabilities)
    }

    public func liability(_ id: UUID) -> Liability? {
        liabilities.first { $0.id == id }
    }

    nonisolated public static func load(defaults: UserDefaults = .standard) -> [Liability] {
        open(defaults).value ?? []
    }
}

extension Liability {
    /// Only flat installments have a known relationship between amounts paid and
    /// completed periods. The first installment absorbs the rounding remainder.
    var remainingInstallments: Int? {
        guard type == .installment, (aprBps ?? 0) == 0, totalRepayable == nil,
              let termMonths, (1...AmortizationCalculator.maxMonths).contains(termMonths),
              totalAmount.amountMinor > 0 else { return nil }
        let base = totalAmount.amountMinor / Int64(termMonths)
        let left = remainingAmount.amountMinor
        guard left > 0 else { return 0 }
        guard base > 0 else { return 1 }
        return Int(min(Int64(termMonths), (left - 1) / base + 1))
    }
}

// MARK: - Account-backed payments

extension LiabilityStore {
    /// No second copy of names, notes or balances. Bind the reservation to the exact
    /// debit and both debt revisions. Keep the due date selected at confirmation
    /// even if the reporting time zone changes before recovery.
    private struct PendingPayment: Codable {
        let generation: UUID?
        let transactionID: UUID
        let liabilityID: UUID
        let debit: String
        let before: String
        let after: String
        let dueDate: Date?

        static func digest<T: Codable & Sendable>(_ value: T) throws -> String {
            DurabilitySection.digest(try DurabilityPayloadCoder.encode(value, recordCount: 1))
        }

        init(generation: UUID?, transaction: Transaction, from original: Liability, to updated: Liability) throws {
            self.generation = generation
            transactionID = transaction.id
            liabilityID = original.id
            debit = try Self.digest(transaction)
            before = try Self.digest(original)
            after = try Self.digest(updated)
            dueDate = updated.dueDate
        }
    }

    // Multiple views and archive adapters can own separate instances. Never let
    // recovery interpret an in-flight insert as a missing debit while we await.
    private static var inFlight = Set<UUID>()

    func postPayment(of amount: Money, on snapshot: Liability, from account: Account,
                     using repository: any TransactionRepository,
                     makeDebit: (Money) -> Transaction) async throws {
        try slot.requireCurrent()
        try pending.requireCurrent()
        var updated = snapshot
        let result = try Self.apply(amount, to: &updated)
        if let existing = pending.value {
            let previous = try await recover(existing, using: repository)
            guard let previous, previous.accountId == account.id, previous.amount == result.applied,
                  try PendingPayment.digest(snapshot) == existing.before else {
                throw TransactionStoreError.stalePosting
            }
            return
        }
        let generation = try await CaptureClaimJournal.generation(for: repository)
        try requireCurrent()
        guard liability(snapshot.id) == snapshot else { throw TransactionStoreError.stalePosting }
        let transaction = makeDebit(result.applied)
        guard transaction.amount == result.applied, transaction.direction == .debit,
              transaction.accountId == account.id else { throw TransactionStoreError.stalePosting }
        let intent = try PendingPayment(generation: generation, transaction: transaction, from: snapshot, to: updated)
        guard Self.inFlight.insert(transaction.id).inserted else { throw TransactionStoreError.stalePosting }
        defer { Self.inFlight.remove(transaction.id) }

        try CaptureClaimJournal.validate(generation)
        try pending.replace(intent)
        try flush()
        // A successful synchronize can precede publication of the preferences
        // file. Before writing a real debit, require both the reservation and
        // the debt revision to have reached the same durable snapshot.
        if slot.defaults === UserDefaults.standard {
            guard let bundle = Bundle.main.bundleIdentifier, let reservation = pending.bytes,
                  let previous = slot.bytes else { throw TransactionStoreError.stalePosting }
            let url = URL.libraryDirectory.appendingPathComponent("Preferences").appendingPathComponent(bundle + ".plist")
            let confirmed = try await DurabilityDefaultsDiskVerifier.awaitPublication {
                guard FileManager.default.fileExists(atPath: url.path) else { return false }
                let data = try Data(contentsOf: url, options: .mappedIfSafe)
                guard let domain = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { throw TransactionStoreError.stalePosting }
                return domain[Self.paymentKey] as? Data == reservation && domain[Self.storageKey] as? Data == previous
            }
            guard confirmed else { throw TransactionStoreError.stalePosting }
            try CaptureClaimJournal.validate(generation)
        }
        try slot.requireCurrent()
        try pending.requireCurrent()
        do {
            if let ledger = repository as? TransactionStore {
                try await ledger.insertManual(transaction, expectedAccount: account)
            } else {
                try await repository.insert(transaction)
            }
        } catch {
            // A rejected account must remain retryable. If commit status is
            // ambiguous, retain the reservation until a verified read resolves it.
            if try await repository.fetch(id: transaction.id) == nil {
                try finish(intent, posted: nil)
            }
            throw error
        }
        guard let posted = try await repository.fetch(id: transaction.id) else {
            throw TransactionStoreError.stalePosting
        }
        try finish(intent, posted: posted)
    }

    /// Safe on relaunch and repeated calls. Recovery never inserts a transaction.
    @discardableResult
    func recoverPendingPayment(using repository: any TransactionRepository) async throws -> Bool {
        try slot.requireCurrent()
        try pending.requireCurrent()
        guard let intent = pending.value else { return false }
        return try await recover(intent, using: repository) != nil
    }

    private func recover(_ intent: PendingPayment, using repository: any TransactionRepository) async throws -> Transaction? {
        guard Self.inFlight.insert(intent.transactionID).inserted else { throw TransactionStoreError.stalePosting }
        defer { Self.inFlight.remove(intent.transactionID) }
        // A replacement or demo ledger cannot prove that an original debit is absent.
        guard try await CaptureClaimJournal.generation(for: repository) == intent.generation else {
            throw TransactionStoreError.stalePosting
        }
        let posted = try await repository.fetch(id: intent.transactionID)
        try finish(intent, posted: posted)
        return posted
    }

    private func finish(_ intent: PendingPayment, posted: Transaction?) throws {
        try CaptureClaimJournal.validate(intent.generation)
        try slot.requireCurrent()
        try pending.requireCurrent()
        guard pending.value?.transactionID == intent.transactionID,
              let index = liabilities.firstIndex(where: { $0.id == intent.liabilityID }) else {
            throw TransactionStoreError.stalePosting
        }
        let revision = try PendingPayment.digest(liabilities[index])
        if let posted {
            guard posted.id == intent.transactionID, posted.direction == .debit,
                  try PendingPayment.digest(posted) == intent.debit else { throw TransactionStoreError.stalePosting }
            if revision != intent.after {
                guard revision == intent.before else { throw TransactionStoreError.stalePosting }
                var next = liabilities
                let result = try Self.apply(posted.amount, to: &next[index])
                next[index].dueDate = intent.dueDate
                guard result.applied == posted.amount, try PendingPayment.digest(next[index]) == intent.after else {
                    throw TransactionStoreError.stalePosting
                }
                try slot.replace(next)
                liabilities = next
            }
        } else {
            // Interrupted before insertion. Do not issue a debit during recovery.
            guard revision == intent.before else { throw TransactionStoreError.stalePosting }
        }
        try flush()
        try pending.replace(nil)
    }

    /// Request a defaults flush before crossing stores and before removing the
    /// reservation. A visible read-back alone is not an acknowledgement of a flush.
    private func flush() throws {
        guard slot.defaults.synchronize() else {
            throw DefaultsJSON.report(DefaultsJSON.Failure.writeDenied, key: Self.paymentKey)
        }
    }
}
