import Foundation
import SwiftData
import UIKit

/// OCR is evidence. Only an explicit link or a confirmed, compatible purchase can
/// attach a photo. Revalidate both the account and the reviewed matches under the
/// same lease as capture so a concurrent SMS cannot slip between review and save.
@MainActor
struct ReceiptDecisionService {
    enum Failure: Error { case invalid, stale, alreadyAttached, photoSave }
    enum Decision { case link(UUID), purchase(UUID) }
    struct Draft: Identifiable {
        let id: UUID
        let generation: UUID?
        let amount: Money
        let date: Date
        let merchant: String?
        let accounts: [Account]
        let matches: [Transaction]
    }

    private let transactions: any TransactionRepository
    private let accounts: any AccountRepository
    private let savePhoto: @MainActor (UIImage, UUID) throws -> Void

    init(transactions: any TransactionRepository, accounts: any AccountRepository,
         savePhoto: @escaping @MainActor (UIImage, UUID) throws -> Void = { image, id in
             _ = try ReceiptImageStore.directoryOrThrow()
             try ReceiptImageStore.shared.save(image, for: id)
         }) {
        self.transactions = transactions
        self.accounts = accounts
        self.savePhoto = savePhoto
    }

    // A receipt may carry only a calendar date. Include adjacent days to cover
    // midnight and settlement delays. Candidates never authorize a silent link.
    nonisolated private static let window: TimeInterval = 2 * 86400

    nonisolated private static func eligible(_ tx: Transaction, amount: Money) -> Bool {
        tx.direction == .debit && tx.status == .posted && tx.linkedTransferId == nil
            && !tx.isSampleData && (tx.amount == amount || tx.originalAmount == amount)
            && SettlementEvidence.corrected(tx).status == .posted
    }

    nonisolated private static func matches(_ amount: Money, date: Date, in context: ModelContext) throws -> [Transaction] {
        let start = date.addingTimeInterval(-window)
        let end = date.addingTimeInterval(window)
        let minor = amount.amountMinor
        let filter = #Predicate<TransactionDTO> {
            $0.date >= start && $0.date <= end && ($0.amountMinor == minor || $0.originalAmountMinor == minor)
        }
        return try context.fetch(FetchDescriptor(predicate: filter)).map(\.domainModel)
            .filter { eligible($0, amount: amount) }
    }

    nonisolated static func hasPriorReceipt(for tx: Transaction, in context: ModelContext) throws -> Bool {
        guard tx.direction == .debit, tx.status == .posted else { return false }
        return try matches(tx.amount, date: tx.date, in: context).contains { candidate in
            candidate.fieldProvenance?["amount"]?.source == "receiptScan"
                && (candidate.accountId == tx.accountId || tx.accountId == IngestionComposition.unassignedAccountId)
        }
    }

    func prepare(outcome: ReceiptParseOutcome) async throws -> Draft {
        let generation = try await CaptureClaimJournal.generation(for: transactions)
        let result = outcome.result
        guard let amount = result.amount.value, amount.amountMinor > 0,
              Currency(validatingCode: amount.currency.code) == amount.currency,
              result.status == .posted, !result.needsDeclineConfirmation,
              result.direction.value == .debit,
              SettlementEvidence.nonMovementStatus(in: result.rawMessage) == nil,
              !SettlementEvidence.isAdvisoryAlert(result.rawMessage, source: .shortcutsSMS),
              SettlementEvidence.providerReceipt(result.rawMessage, source: .shortcutsSMS) == nil else {
            throw Failure.invalid
        }
        let date = result.date.value ?? Date()
        let candidates = try await transactions.fetch(query: TransactionQuery(
            from: date.addingTimeInterval(-Self.window), to: date.addingTimeInterval(Self.window)
        )).filter { Self.eligible($0, amount: amount) }
        let available = try await accounts.fetchAll().filter {
            !$0.isArchived && $0.id != IngestionComposition.unassignedAccountId && $0.currency == amount.currency
        }
        return Draft(id: UUID(), generation: generation, amount: amount, date: date, merchant: outcome.merchantGuess,
                     accounts: available, matches: candidates)
    }

    func commit(_ draft: Draft, decision: Decision, image: UIImage) async throws -> UUID {
        guard let store = transactions as? TransactionStore else { throw Failure.stale }
        try Task.checkCancellation()
        let container = store.modelContainer
        let lease = try DurabilityWriteGate.beginWrite(in: container)
        defer { DurabilityWriteGate.endWrite(lease) }
        do { try CaptureClaimJournal.validate(draft.generation) }
        catch { throw Failure.stale }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let target: UUID
        switch decision {
        case .link(let id):
            guard let reviewed = draft.matches.first(where: { $0.id == id }),
                  let current = try CaptureClaimJournal.row(id, in: context),
                  TransactionStore.matchesPersistedSnapshot(current, reviewed),
                  Self.eligible(current, amount: draft.amount) else { throw Failure.stale }
            target = id
        case .purchase(let id):
            guard let expected = draft.accounts.first(where: { $0.id == id }),
                  expected.currency == draft.amount.currency, !expected.isArchived,
                  id != IngestionComposition.unassignedAccountId else { throw Failure.stale }
            let filter = #Predicate<AccountDTO> { $0.id == id && $0.removedAt == nil }
            guard try context.fetch(FetchDescriptor(predicate: filter)).first?.domainModel == expected else {
                throw Failure.stale
            }
            target = draft.id
            if let prior = try CaptureClaimJournal.row(target, in: context) {
                guard prior.accountId == id, prior.amount == draft.amount, prior.date == draft.date,
                      Self.eligible(prior, amount: draft.amount) else { throw Failure.stale }
            } else {
                let now = try Self.matches(draft.amount, date: draft.date, in: context)
                guard Set(now) == Set(draft.matches) else { throw Failure.stale }
                let transaction = Transaction(
                    id: target, accountId: id, amount: draft.amount, direction: .debit,
                    date: draft.date, merchantName: draft.merchant, confidence: .low,
                    fieldProvenance: ["amount": FieldProvenanceEntry(source: "receiptScan", score: Confidence.low.score)]
                )
                context.insert(TransactionDTO(transaction: transaction))
                try context.save()
                TransactionStore.bumpEpoch()
            }
        }
        guard !ReceiptImageStore.hasReceipt(for: target) else { throw Failure.alreadyAttached }
        do { try savePhoto(image, target) }
        catch { throw Failure.photoSave }
        return target
    }
}
