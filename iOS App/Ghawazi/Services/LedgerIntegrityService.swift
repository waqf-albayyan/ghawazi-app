// Opt-in, evidence-backed corrections preserve source records and keep uncertain identity/duplicates reviewable.
import Foundation

public struct LedgerIntegrityProposal: Identifiable, Sendable {
    public var id: UUID { original.id }
    public let original: Transaction
    public let corrected: Transaction
}

public enum LedgerIntegrityError: Error { case staleProposal, missingTransaction }

public struct LedgerIntegrityService: Sendable {
    let repository: any TransactionRepository
    public init(repository: any TransactionRepository) { self.repository = repository }

    public func settlementProposals() async throws -> [LedgerIntegrityProposal] {
        try await repository.fetchAll().compactMap { transaction in
            let corrected = SettlementEvidence.corrected(transaction)
            return corrected == transaction ? nil : LedgerIntegrityProposal(original: transaction, corrected: corrected)
        }
    }

    /// Applying is explicit. A stale preview never overwrites a more recent user edit.
    public func apply(_ proposal: LedgerIntegrityProposal) async throws {
        guard let current = try await repository.fetch(id: proposal.id) else { throw LedgerIntegrityError.missingTransaction }
        if current == proposal.corrected { return } // repeated confirmation is idempotent
        guard current == proposal.original else { throw LedgerIntegrityError.staleProposal }
        try await repository.update(proposal.corrected)
    }

    /// Requires explicit ownership confirmation; matching amount/day alone never selects this action.
    public func confirmInternalTransfer(id: UUID) async throws {
        guard var transaction = try await repository.fetch(id: id) else { throw LedgerIntegrityError.missingTransaction }
        transaction.excludedFromReports = true
        transaction = transaction.addingTag("internal-transfer-confirmed")
        try await repository.update(transaction)
    }

    /// Family support remains a real credit, with no invented salary or reimbursement category.
    public func confirmFamilyFunding(id: UUID) async throws {
        guard var transaction = try await repository.fetch(id: id) else { throw LedgerIntegrityError.missingTransaction }
        transaction.categoryId = nil
        transaction = transaction.addingTag("family-funding-confirmed")
        var provenance = transaction.fieldProvenance ?? [:]
        provenance["category"] = FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1)
        transaction.fieldProvenance = provenance
        try await repository.update(transaction)
    }

    /// A human-supplied category always outranks an advisory model suggestion.
    public func confirmCategory(id: UUID, categoryId: UUID?) async throws {
        guard var transaction = try await repository.fetch(id: id) else { throw LedgerIntegrityError.missingTransaction }
        transaction.categoryId = categoryId
        var provenance = transaction.fieldProvenance ?? [:]
        provenance["category"] = FieldProvenanceEntry(source: FieldProvenanceEntry.userSource, score: 1)
        transaction.fieldProvenance = provenance
        try await repository.update(transaction)
    }
}
