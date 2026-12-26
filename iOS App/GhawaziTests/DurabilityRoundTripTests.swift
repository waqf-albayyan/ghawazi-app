// DATA-001 — integration coverage for the closed durability inventory and transactional restore.
import XCTest
import SwiftData
@testable import Ghawazi

@MainActor
final class DurabilityRoundTripTests: XCTestCase {

    private let fixedDate = Date(timeIntervalSinceReferenceDate: 654_321)

    func testCompleteArchiveRoundTripsEveryDomainWithRelationshipsAndMoneySemantics() async throws {
        let source = try makeGraph()
        let ids = try await seed(source, variant: 1, namespace: 1)
        let archive = try await source.registry.makeArchive(
            purpose: .completePortableArchive,
            createdAt: fixedDate
        )

        XCTAssertEqual(archive.sections.map(\.id), DurabilityDomainID.allCases)
        XCTAssertTrue(archive.sections.allSatisfy { $0.recordCount > 0 })

        let target = try makeGraph()
        try await target.registry.restore(try DurabilityArchiveCoder.encode(archive))

        let restored = try await target.registry.makeArchive(
            purpose: .completePortableArchive,
            createdAt: fixedDate
        )
        XCTAssertEqual(restored, archive)

        let accounts = try await target.accounts.fetchAll(includeArchived: true)
        let transactions = try await target.transactions.fetchAll()
        XCTAssertEqual(accounts.map(\.id), [ids.account])
        XCTAssertEqual(transactions.map(\.id), [ids.transaction])
        XCTAssertEqual(transactions.first?.accountId, ids.account)
        XCTAssertEqual(transactions.first?.amount.amountMinor, 1_001)
        XCTAssertEqual(transactions.first?.amount.currency.code, "OMR")
        XCTAssertEqual(transactions.first?.amount.currency.minorUnitScale, 3)
        XCTAssertEqual(target.goals.goals.map(\.boundAccountID), [ids.account])
        XCTAssertEqual(target.recurring.items.map(\.accountId), [ids.account])
        XCTAssertEqual(target.liabilities.liabilities.map(\.accountId), [ids.account])
        XCTAssertEqual(target.islamic.sadaqah.map(\.linkedTransactionId), [ids.transaction])
        XCTAssertEqual(target.sharing.splits.map(\.transactionId), [ids.transaction])
        XCTAssertEqual(Set(target.manualAssets.assets.map(\.id)).count, target.manualAssets.assets.count)
        XCTAssertEqual(Set(target.budgets.budgets.map(\.id)).count, target.budgets.budgets.count)
        XCTAssertEqual(target.salary.profile?.amountMinor, 900_001)
        XCTAssertEqual(target.salary.profile?.currency.minorUnitScale, 3)
    }

    func testRecoveryArchiveAlsoRoundTripsEveryRequiredDomain() async throws {
        let source = try makeGraph()
        _ = try await seed(source, variant: 3, namespace: 1)
        let archive = try await source.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)

        let target = try makeGraph()
        try await target.registry.restore(try DurabilityArchiveCoder.encode(archive))
        let restored = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)

        XCTAssertEqual(restored, archive)
    }

    func testScopedRestoreChangesOnlyCoreAndKeepsEveryOmittedSectionByteForByte() async throws {
        let source = try makeGraph()
        _ = try await seed(source, variant: 1, namespace: 1)
        let scoped = try await source.registry.makeArchive(
            purpose: .scopedTransactionExport,
            createdAt: fixedDate
        )

        let target = try makeGraph()
        _ = try await seed(target, variant: 2, namespace: 1)
        let before = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)
        try await target.registry.restore(try DurabilityArchiveCoder.encode(scoped))
        let after = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)

        let omitted = Set(DurabilityDomainID.allCases).subtracting([.accounts, .transactions])
        for id in omitted {
            XCTAssertEqual(section(id, in: after)?.payload, section(id, in: before)?.payload, "changed \(id)")
        }
        let restoredTransactions = try await target.transactions.fetchAll()
        let restoredAccounts = try await target.accounts.fetchAll(includeArchived: true)
        XCTAssertEqual(restoredTransactions.first?.amount.amountMinor, 1_001)
        XCTAssertEqual(target.recurring.items.first?.accountId, restoredAccounts.first?.id)
    }

    func testScopedRestoreThatWouldOrphanRetainedSideRelationsRejectsBeforeWrites() async throws {
        let source = try makeGraph()
        _ = try await seed(source, variant: 1, namespace: 2)
        let scoped = try await source.registry.makeArchive(
            purpose: .scopedTransactionExport,
            createdAt: fixedDate
        )

        let target = try makeGraph()
        _ = try await seed(target, variant: 2, namespace: 1)
        let before = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)

        do {
            try await target.registry.restore(try DurabilityArchiveCoder.encode(scoped))
            XCTFail("Expected retained side-store relationship validation to reject")
        } catch let error as DurabilityArchiveError {
            guard case .referentialIntegrity = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let after = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)
        XCTAssertEqual(after, before)
    }

    func testApplyFailureAtEveryAdapterBoundaryRollsBackEveryStore() async throws {
        let source = try makeGraph()
        _ = try await seed(source, variant: 1, namespace: 1)
        let incoming = try await source.registry.makeArchive(
            purpose: .completePortableArchive,
            createdAt: fixedDate
        )
        let encoded = try DurabilityArchiveCoder.encode(incoming)

        for failingID in DurabilityDomainID.allCases {
            let target = try makeGraph()
            _ = try await seed(target, variant: 9, namespace: 1)
            let before = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)
            let adapters: [any DurabilityDomainAdapter] = target.registry.adapters.map { adapter in
                if adapter.descriptor.id == failingID {
                    return FaultOnceAdapter(base: adapter)
                }
                return adapter
            }
            let injected = try DurabilityDomainRegistry(adapters: adapters)

            do {
                try await injected.restore(encoded)
                XCTFail("Expected injected apply failure for \(failingID)")
            } catch let error as DurabilityArchiveError {
                guard case .applyFailed(failingID) = error else {
                    return XCTFail("Unexpected error for \(failingID): \(error)")
                }
            }

            let after = try await target.registry.makeArchive(purpose: .recoverySnapshot, createdAt: fixedDate)
            XCTAssertEqual(after, before, "rollback differed after failing \(failingID)")
        }
    }

    // MARK: - Fixtures

    private func makeGraph() throws -> StoreGraph {
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        let defaults = UserDefaults(suiteName: "durability.\(UUID().uuidString)")!

        let graph = StoreGraph(
            transactions: TransactionStore(modelContainer: container),
            accounts: AccountStore(modelContainer: container),
            islamic: IslamicFinanceStore(defaults: defaults),
            nisab: NisabSettingsStore(defaults: defaults),
            goals: GoalStore(defaults: defaults),
            recurring: RecurringStore(defaults: defaults),
            liabilities: LiabilityStore(defaults: defaults),
            sharing: SharingStore(defaults: defaults),
            recurringEnvelopes: RecurringEnvelopeStore(defaults: defaults),
            manualAssets: ManualAssetStore(defaults: defaults),
            budgets: BudgetStore(defaults: defaults),
            salary: SalaryStore(defaults: defaults)
        )
        graph.registry = try DurabilityDomainRegistry(
            transactions: graph.transactions,
            accounts: graph.accounts,
            islamicFinance: graph.islamic,
            nisabSettings: graph.nisab,
            goals: graph.goals,
            recurringItems: graph.recurring,
            liabilities: graph.liabilities,
            sharing: graph.sharing,
            recurringEnvelopes: graph.recurringEnvelopes,
            manualAssets: graph.manualAssets,
            budgets: graph.budgets,
            salary: graph.salary
        )
        return graph
    }

    private func seed(_ graph: StoreGraph, variant: Int, namespace: Int) async throws -> SeedIDs {
        let accountID = uuid(namespace, 1)
        let transactionID = uuid(namespace, 2)
        let created = Date(timeIntervalSinceReferenceDate: TimeInterval(10_000 + variant))
        let omr = Currency(code: "OMR", minorUnitScale: 3)
        let usd = Currency(code: "USD", minorUnitScale: 2)

        try await graph.accounts.insert(Account(
            id: accountID, name: "Account \(variant)", bankName: "Bank", type: .debit, currency: omr,
            openingBalance: Money(amountMinor: Int64(50_000 + variant), currency: omr),
            openingBalanceAsOf: created, maskedReference: "****000\(variant)"
        ))
        try await graph.transactions.insert(Transaction(
            id: transactionID, accountId: accountID,
            amount: Money(amountMinor: Int64(1_000 + variant), currency: omr), direction: .debit,
            date: created, merchantName: "Merchant \(variant)", note: "note", rawMessage: "raw \(variant)",
            tags: ["seed"], reference: "REF-\(variant)", createdAt: created
        ))

        graph.islamic.upsertHolding(MetalHolding(
            id: uuid(namespace, 3), metal: .gold, weightMilligrams: Int64(85_000 + variant),
            purityPerMille: 916, label: "Gold \(variant)", createdAt: created
        ))
        graph.islamic.setPrice(MetalPrice(
            metal: .gold, pricePerGramMinor: Int64(25_000 + variant), currency: omr, asOf: created
        ))
        graph.islamic.addSadaqah(SadaqahEntry(
            id: uuid(namespace, 4), kind: .sadaqah,
            amount: Money(amountMinor: Int64(300 + variant), currency: omr), date: created,
            recipient: "Cause", linkedTransactionId: transactionID, createdAt: created
        ))
        graph.islamic.upsertEnvelope(SpendingEnvelope(
            id: uuid(namespace, 5), season: .custom, name: "Season \(variant)",
            target: Money(amountMinor: Int64(20_000 + variant), currency: omr),
            startDate: created, endDate: created.addingTimeInterval(86_400), createdAt: created
        ))
        graph.islamic.upsertGoldGoal(GoldGoal(
            id: uuid(namespace, 6), name: "Gold goal \(variant)", targetMilligrams: 100_000,
            targetDate: created.addingTimeInterval(172_800), createdAt: created
        ))
        graph.islamic.startHawl(at: created)
        graph.nisab.setGoldMilligrams(Int64(86_000 + variant))
        graph.nisab.setSilverMilligrams(Int64(596_000 + variant))

        graph.goals.upsert(Goal(
            id: uuid(namespace, 7), name: "Goal \(variant)", currency: usd,
            targetMinor: Int64(100_000 + variant),
            entries: [GoalEntry(id: uuid(namespace, 8), amountMinor: Int64(5_000 + variant), date: created)],
            boundAccountID: accountID, createdAt: created
        ))
        graph.recurring.upsert(RecurringItem(
            id: uuid(namespace, 9), name: "Rent \(variant)",
            amount: Money(amountMinor: Int64(400_000 + variant), currency: omr), frequency: .monthly,
            accountId: accountID, nextDueDate: created, createdAt: created
        ))
        graph.liabilities.upsert(Liability(
            id: uuid(namespace, 10), accountId: accountID, name: "Loan \(variant)", type: .loan,
            totalAmount: Money(amountMinor: Int64(2_000_000 + variant), currency: omr),
            remainingAmount: Money(amountMinor: Int64(1_000_000 + variant), currency: omr),
            dueDate: created, createdAt: created
        ))
        graph.sharing.upsertSplit(BillSplit(
            id: uuid(namespace, 11), title: "Dinner \(variant)", currency: omr,
            totalMinor: Int64(20_000 + variant), date: created, transactionId: transactionID,
            createdAt: created
        ))
        graph.recurringEnvelopes.upsert(RecurringEnvelope(
            id: uuid(namespace, 12), name: "Groceries \(variant)",
            target: Money(amountMinor: Int64(120_000 + variant), currency: omr),
            period: .monthly, createdAt: created
        ))
        graph.manualAssets.upsert(ManualAsset(
            id: uuid(namespace, 13), name: "Property \(variant)", type: .property,
            currentValue: Money(amountMinor: Int64(50_000_000 + variant), currency: usd),
            note: "seed", appreciationBps: 250, valuedAt: created, createdAt: created
        ))
        let budgetID = uuid(namespace, 14)
        graph.budgets.upsert(Budget(
            id: budgetID, name: "Budget \(variant)", currency: omr,
            capMinor: Int64(200_000 + variant), rolloverPolicy: .carryAndBorrow,
            rolloverEntries: [BudgetRolloverEntry(
                id: uuid(namespace, 15), budgetID: budgetID, amountMinor: 5_000,
                currency: omr, struckAt: created
            )],
            createdAt: created
        ))
        graph.salary.save(SalaryProfile(
            id: uuid(namespace, 16), amountMinor: Int64(900_000 + variant), currency: omr,
            payday: 25, bufferBps: 500, createdAt: created
        ))

        return SeedIDs(account: accountID, transaction: transactionID)
    }

    private func section(_ id: DurabilityDomainID, in archive: DurabilityArchive) -> DurabilitySection? {
        archive.sections.first { $0.id == id }
    }

    private func uuid(_ namespace: Int, _ value: Int) -> UUID {
        UUID(uuidString: String(format: "%08X-0000-0000-%04X-%012X", namespace, namespace, value))!
    }
}

@MainActor
private final class StoreGraph {
    let transactions: TransactionStore
    let accounts: AccountStore
    let islamic: IslamicFinanceStore
    let nisab: NisabSettingsStore
    let goals: GoalStore
    let recurring: RecurringStore
    let liabilities: LiabilityStore
    let sharing: SharingStore
    let recurringEnvelopes: RecurringEnvelopeStore
    let manualAssets: ManualAssetStore
    let budgets: BudgetStore
    let salary: SalaryStore
    var registry: DurabilityDomainRegistry!

    init(
        transactions: TransactionStore, accounts: AccountStore,
        islamic: IslamicFinanceStore, nisab: NisabSettingsStore, goals: GoalStore,
        recurring: RecurringStore, liabilities: LiabilityStore, sharing: SharingStore,
        recurringEnvelopes: RecurringEnvelopeStore, manualAssets: ManualAssetStore,
        budgets: BudgetStore, salary: SalaryStore
    ) {
        self.transactions = transactions
        self.accounts = accounts
        self.islamic = islamic
        self.nisab = nisab
        self.goals = goals
        self.recurring = recurring
        self.liabilities = liabilities
        self.sharing = sharing
        self.recurringEnvelopes = recurringEnvelopes
        self.manualAssets = manualAssets
        self.budgets = budgets
        self.salary = salary
    }
}

private struct SeedIDs {
    let account: UUID
    let transaction: UUID
}

private enum InjectedFailure: Error { case once }

private actor FailureGate {
    private var armed = true
    func take() -> Bool {
        guard armed else { return false }
        armed = false
        return true
    }
}

private struct FaultOnceAdapter: DurabilityDomainAdapter {
    let descriptor: DurabilityDomainDescriptor
    private let base: any DurabilityDomainAdapter
    private let gate = FailureGate()

    init(base: any DurabilityDomainAdapter) {
        self.base = base
        self.descriptor = base.descriptor
    }

    func exportPayload() async throws -> Data { try await base.exportPayload() }
    func validateImport(_ payload: Data) async throws { try await base.validateImport(payload) }
    func replaceAll(with payload: Data) async throws {
        if await gate.take() { throw InjectedFailure.once }
        try await base.replaceAll(with: payload)
    }
}

extension DurabilityRoundTripTests {
    func testReviewedPortableRestoreBothEncodingsAllDomainsAndRepeat() async throws {
        let source = try makeGraph()
        _ = try await seed(source, variant: 1, namespace: 1)
        let expected = try await source.registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
        let bytes = try DurabilityArchiveCoder.encode(expected)
        let password = "Test fixture 574!"
        let protected = try EncryptedExportCoder.verifiedExport(bytes, password: password)
        for data in [bytes, protected] {
            let target = try makeGraph()
            let service = BackupService(transactions: target.transactions, accounts: target.accounts,
                                        destination: FileBackupDestination(url: FileManager.default.temporaryDirectory),
                                        durabilityRegistry: target.registry)
            for _ in 0..<2 {
                let review = try await service.reviewRestore(data, password: password)
                XCTAssertEqual(review.domains.map(\.id), DurabilityDomainID.allCases)
                try await service.applyReviewed(review, preferDomains: Set(DurabilityDomainID.allCases))
                let actual = try await target.registry.makeArchive(purpose: .completePortableArchive, createdAt: fixedDate)
                XCTAssertEqual(actual, expected)
            }
        }
    }

    func testReviewedRecoveryReplacesLocalOnlyRowsButRetainsPurge() async throws {
        let source = try makeGraph()
        let ids = try await seed(source, variant: 1, namespace: 1)
        let backup = try await source.registry.makeArchive(purpose: .recoverySnapshot)
        let target = try makeGraph()
        _ = try await seed(target, variant: 2, namespace: 1)
        try await target.transactions.deleteRawMessage(id: ids.transaction)
        try await target.accounts.insert(Account(name: "Extra", type: .cash, currency: .omr))
        let service = BackupService(transactions: target.transactions, accounts: target.accounts,
                                    destination: FileBackupDestination(url: FileManager.default.temporaryDirectory),
                                    durabilityRegistry: target.registry)
        let review = try await service.reviewRestore(DurabilityArchiveCoder.encode(backup))
        XCTAssertEqual(review.domains.first { $0.id == .accounts }?.removals, 1)
        try await service.applyReviewed(review)
        let rows = try await target.transactions.fetchAll()
        XCTAssertEqual(rows.first?.amount.amountMinor, 1001)
        XCTAssertNil(rows.first?.rawMessage)
        let accounts = try await target.accounts.fetchAll(includeArchived: true)
        XCTAssertEqual(accounts.map(\.id), [ids.account])
    }

    func testScopedSchedulesUseDueDateAndExcludePrivateFields() async throws {
        let graph = try makeGraph()
        _ = try await seed(graph, variant: 1, namespace: 1)
        let ledger = DataEgressLedger(defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let exporter = LocalDataExportService(transactionRepository: graph.transactions,
                                             accountRepository: graph.accounts, egressLedger: ledger,
                                             durabilityRegistry: graph.registry)
        let date = try XCTUnwrap(graph.recurring.items.first?.nextDueDate)
        let data = try await exporter.scopedShare(start: date, end: date, expenses: false, incomes: false,
                                                  schedules: true)
        let archive = try await graph.registry.validateArchive(data)
        XCTAssertEqual(archive.sections.map(\.id), [.accounts, .transactions, .recurringItems])
        XCTAssertEqual(archive.sections.map(\.recordCount), [1, 0, 1])
        for section in archive.sections {
            XCTAssertFalse(String(decoding: section.payload, as: UTF8.self).contains("Rent 1"))
        }
    }
}
