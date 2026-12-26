import SwiftData
import UIKit
import XCTest
@testable import Ghawazi

@MainActor
final class PortabilityJourneys: XCTestCase {
    private struct Location {
        let directory: URL
        let suite: String
        var backup: URL { directory.appendingPathComponent("fixture.ghawazibackup") }
    }

    private struct Ledger {
        let accounts: AccountStore
        let rows: TransactionStore
        let recurring: RecurringStore
        let sharing: SharingStore
        let registry: DurabilityDomainRegistry
        let defaults: UserDefaults
    }

    private struct FixtureKey: BackupKeyProviding {
        let value = UUID().uuidString + "Aa1!"
        func passphrase() throws -> String { value }
    }

    private func location() throws -> Location {
        let suite = "test.portability." + UUID().uuidString
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = TransactionStore.mutationStateFileURLOverride
        addTeardownBlock {
            TransactionStore.mutationStateFileURLOverride = previous
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return Location(directory: directory, suite: suite)
    }

    // The epoch override is process-wide. Exercise these locations sequentially, reopening
    // before changing destinations. Never register a test container as the application's store.
    private func open(_ location: Location) throws -> Ledger {
        TransactionStore.mutationStateFileURLOverride = location.directory.appendingPathComponent("epoch.json")
        // Omit the hosted sync outbox. Local deletes must never request the app's sync identity.
        let schema = Schema([TransactionDTO.self, AccountDTO.self])
        let configuration = ModelConfiguration(url: location.directory.appendingPathComponent("ledger.store"),
                                               cloudKitDatabase: .none)
        let db = try ModelContainer(for: schema, configurations: configuration)
        let accounts = AccountStore(modelContainer: db)
        let rows = TransactionStore(modelContainer: db)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: location.suite))
        let recurring = RecurringStore(defaults: defaults)
        let sharing = SharingStore(defaults: defaults)
        let preferences = try FileManager.default.url(for: .libraryDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: false)
            .appendingPathComponent("Preferences").appendingPathComponent(location.suite + ".plist")
        let registry = try DurabilityDomainRegistry(
            transactions: rows, accounts: accounts,
            islamicFinance: IslamicFinanceStore(defaults: defaults),
            nisabSettings: NisabSettingsStore(defaults: defaults),
            goals: GoalStore(defaults: defaults), recurringItems: recurring,
            liabilities: LiabilityStore(defaults: defaults), sharing: sharing,
            recurringEnvelopes: RecurringEnvelopeStore(defaults: defaults),
            manualAssets: ManualAssetStore(defaults: defaults),
            budgets: BudgetStore(defaults: defaults), salary: SalaryStore(defaults: defaults),
            restoreCoordinator: DurabilityRestoreCoordinator(directory: location.directory.appendingPathComponent("journal")),
            persistedStateVerifier: { archive in
                guard UserDefaults(suiteName: location.suite)?.synchronize() == true else { return false }
                return try await DurabilityDefaultsDiskVerifier.verifyAfterFlush(archive: archive, preferencesURL: preferences)
            }
        )
        return Ledger(accounts: accounts, rows: rows, recurring: recurring, sharing: sharing,
                      registry: registry, defaults: defaults)
    }

    private func purchase(_ account: Account, on day: Date) throws -> Transaction {
        var draft = ManualEntryDraft(accountId: account.id, currency: .usd, amountText: "٨٫١٠",
                                     direction: .debit, date: day, merchantName: "Synthetic", note: "", categoryId: nil)
        let locale = Locale(identifier: "ar_OM")
        XCTAssertEqual(draft.makeTransaction(accountCurrency: account.currency, locale: locale), .failure(.missingSettlement))
        draft.bookedAmountText = "٣٫١٢٥"
        return try draft.makeTransaction(accountCurrency: account.currency, locale: locale).get()
    }

    func testFX_OnlyConfirmedSettlementAffectsBalanceAfterReload() async throws {
        let disk = try location()
        let account = Account(name: "Synthetic bank", type: .debit, currency: .omr)
        let day = Date(timeIntervalSince1970: 1_768_478_400)
        let booked = try purchase(account, on: day)
        let unresolved = Transaction(accountId: account.id, amount: Money(amountMinor: 925, currency: .usd),
                                     direction: .debit, date: day.addingTimeInterval(60))
        do {
            let db = try open(disk)
            try await db.accounts.insert(account)
            try await db.rows.insertManual(booked, expectedAccount: account)
            // Manual entry refuses missing settlement. The ordinary repository can also
            // contain an unresolved foreign row from an older ledger.
            try await db.rows.insert(unresolved)
        }
        let db = try open(disk)
        let accounts = try await db.accounts.fetchAll(includeArchived: true)
        let rows = try await db.rows.fetchAll()
        XCTAssertEqual(accounts, [account])
        XCTAssertEqual(Set(rows.map(\.id)), [booked.id, unresolved.id])
        XCTAssertEqual(rows.count, 2)
        let saved = try XCTUnwrap(rows.first { $0.id == booked.id })
        XCTAssertEqual(saved.originalAmount, Money(amountMinor: 810, currency: .usd))
        XCTAssertEqual(saved.amount, Money(amountMinor: 3_125, currency: .omr))
        XCTAssertEqual(rows.first { $0.id == unresolved.id }, unresolved)
        let projected = try await db.rows.fetchAnalyticRows(query: TransactionQuery())
        let expected = Money(amountMinor: -3_125, currency: .omr)
        let service = BalanceService()
        XCTAssertEqual(service.balance(for: .account(account.id), accounts: accounts, transactions: rows)
            .amount(in: .omr), expected)
        XCTAssertEqual(service.balance(for: .combinedAll, accounts: accounts, rows: projected).amount(in: .omr), expected)
        let report = ReportsViewModel(fetchTransactions: { try await db.rows.fetchAll() },
                                      now: { day }, accounts: accounts)
        await report.load()
        XCTAssertTrue(report.result.unresolved)
        XCTAssertEqual(report.availableCurrencies, [.omr])
        XCTAssertEqual(report.currentSpend.map(\.id), [booked.id])
        XCTAssertEqual(report.figures?.total, saved.amount)
    }

    private final class DeniedWrite: UserDefaults {
        var tracking = false
        var writes: [String] = []
        override func set(_ value: Any?, forKey key: String) {
            if tracking {
                writes.append(key)
                if writes.count == 2 { return }
            }
            super.set(value, forKey: key)
        }
    }

    func testDENY_SecondWriteRollsBackAndOneRetryPersists() throws {
        let disk = try location()
        let defaults = try XCTUnwrap(DeniedWrite(suiteName: disk.suite))
        let store = SharingStore(defaults: defaults)
        let payer = SplitParticipant(name: "Synthetic")
        let home = Household(name: "Fixture", members: [payer])
        let entry = HouseholdLedgerEntry(householdId: home.id, payerId: payer.id, title: "Fixture", amountMinor: 3_125)
        XCTAssertTrue(store.upsertHousehold(home))
        XCTAssertTrue(store.addHouseholdEntry(entry))
        let keys = [SharingStore.householdsKey, SharingStore.householdEntriesKey]
        let before = try keys.map { try XCTUnwrap(defaults.data(forKey: $0)) }
        defaults.tracking = true
        XCTAssertFalse(store.removeHousehold(home))
        defaults.tracking = false
        XCTAssertEqual(defaults.writes, keys + [SharingStore.householdsKey])
        XCTAssertEqual(store.failure, .writeDenied)
        XCTAssertEqual(store.households, [home])
        XCTAssertEqual(store.householdEntries, [entry])
        XCTAssertTrue(defaults.synchronize())
        let reloaded = try XCTUnwrap(UserDefaults(suiteName: disk.suite))
        XCTAssertEqual(try keys.map { try XCTUnwrap(reloaded.data(forKey: $0)) }, before)
        let preserved = SharingStore(defaults: reloaded)
        XCTAssertEqual(preserved.households, [home])
        XCTAssertEqual(preserved.householdEntries, [entry])
        XCTAssertTrue(store.retryLoad())
        XCTAssertNil(store.failure)
        XCTAssertTrue(store.removeHousehold(home))
        XCTAssertTrue(defaults.synchronize())
        let final = SharingStore(defaults: try XCTUnwrap(UserDefaults(suiteName: disk.suite)))
        XCTAssertNil(final.failure)
        XCTAssertTrue(final.households.isEmpty)
        XCTAssertTrue(final.householdEntries.isEmpty)
    }

    func testRACE_NewerReportWinsBeforeAndAfterOlderReadReturns() async throws {
        let disk = try location()
        let db = try open(disk)
        let account = Account(name: "Fixture", type: .debit, currency: .omr)
        let day = Date(timeIntervalSince1970: 1_768_478_400)
        let old = Transaction(accountId: account.id, amount: Money(amountMinor: 9_999, currency: .omr),
                              direction: .debit, date: day)
        let fresh = try purchase(account, on: day)
        try await db.accounts.insert(account)
        try await db.rows.insert(old)
        let started = expectation(description: "Captured earlier ledger")
        var held: CheckedContinuation<Void, Never>?
        var first = true
        var failing = false
        let model = ReportsViewModel(fetchTransactions: {
            if failing { throw CocoaError(.fileReadCorruptFile) }
            let rows = try await db.rows.fetch(query: TransactionQuery())
            if first {
                XCTAssertEqual(rows.map(\.id), [old.id])
                first = false
                try Task.checkCancellation()
                await withCheckedContinuation { held = $0; started.fulfill() }
            }
            return rows
        }, now: { day }, accounts: [account])
        var scope = LedgerReadScope(generation: 1)
        scope.identity = db.rows
        let prior = Task { await model.load(scope: scope) }
        await fulfillment(of: [started], timeout: 5)
        defer { held?.resume() }
        guard held != nil else { prior.cancel(); return XCTFail("First read did not suspend") }
        try await db.rows.delete(id: old.id)
        try await db.rows.insertManual(fresh, expectedAccount: account)
        func verifyLatest() {
            XCTAssertFalse(model.updating)
            XCTAssertFalse(model.loadFailed)
            XCTAssertEqual(model.loadedTransactions.map(\.id), [fresh.id])
            XCTAssertEqual(model.currentSpend.map(\.id), [fresh.id])
            XCTAssertEqual(model.figures?.total, fresh.amount)
        }
        await model.load(scope: scope)
        verifyLatest()
        held?.resume()
        held = nil
        await prior.value
        await model.waitForReport()
        verifyLatest()
        failing = true
        await model.load(scope: scope)
        XCTAssertTrue(model.loadFailed)
        XCTAssertNil(model.report)
        XCTAssertNil(model.figures)
        XCTAssertTrue(model.currentSpend.isEmpty)
        failing = false
        await model.load(scope: scope)
        verifyLatest()
        let persisted = try await open(disk).rows.fetchAll()
        XCTAssertEqual(persisted, [fresh])
    }

    private func assertCancelled(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await operation()
        }
        do {
            try await task.value
            XCTFail("Cancelled operation completed")
        } catch is CancellationError {}
    }

    // prepareShare expires old previews on entry. Only invoke it in an empty test sandbox.
    private func requireShareDirectory(only expected: [String]) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("GhawaziProtectedShares")
        let files: [String]
        do {
            let attributes = try directory.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard attributes.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
            files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            files = []
        }
        guard files == expected else {
            XCTFail("Unexpected protected shares in test sandbox. Refusing to expire unrelated files.")
            throw CocoaError(.fileReadNoPermission)
        }
    }

    func testEXPORT_ProtectedMonthIncludesOnlySelectedAccountAndExpires() async throws {
        let disk = try location()
        let selected = Account(name: "PRIVATE-A", type: .debit, currency: .omr, maskedReference: "PRIVATE-REF")
        let other = Account(name: "PRIVATE-B", type: .debit, currency: .omr)
        let calendar = ReportingService.reportCalendar
        let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: Date(timeIntervalSince1970: 1_768_478_400)))
        let last = month.end.addingTimeInterval(-1)
        var purchase = try self.purchase(selected, on: month.start)
        purchase.merchantName = "PRIVATE-MERCHANT"
        purchase.rawMessage = "PRIVATE-RAW"
        purchase.note = "PRIVATE-NOTE"
        purchase.tags = ["PRIVATE-TAG"]
        purchase.reference = "PRIVATE-REFERENCE"
        let bill = RecurringItem(name: "PRIVATE-BILL", amount: purchase.amount, frequency: .monthly,
                                 accountId: selected.id, nextDueDate: last)
        do {
            let db = try open(disk)
            try await db.accounts.insert(selected)
            try await db.accounts.insert(other)
            func excluded(_ account: Account, _ date: Date, _ direction: TransactionDirection = .debit) -> Transaction {
                Transaction(accountId: account.id, amount: Money(amountMinor: 55_555, currency: .omr),
                            direction: direction, date: date, rawMessage: "PRIVATE-EXCLUDED")
            }
            try await db.rows.insert([purchase, excluded(other, last), excluded(selected, last, .credit),
                                      excluded(selected, month.start.addingTimeInterval(-1)), excluded(selected, month.end)])
            XCTAssertTrue(db.recurring.upsert(bill))
            for (account, date) in [(other, last), (selected, month.end)] {
                XCTAssertTrue(db.recurring.upsert(RecurringItem(name: "PRIVATE-OTHER", amount: bill.amount,
                                                               frequency: .monthly, accountId: account.id, nextDueDate: date)))
            }
            XCTAssertTrue(db.sharing.upsertHousehold(Household(name: "PRIVATE-HOME")))
            XCTAssertTrue(db.defaults.synchronize())
        }
        let db = try open(disk)
        let exporter = LocalDataExportService(transactionRepository: db.rows, accountRepository: db.accounts,
                                              egressLedger: DataEgressLedger(defaults: db.defaults),
                                              durabilityRegistry: db.registry)
        let key = FixtureKey()
        try requireShareDirectory(only: [])
        try await assertCancelled {
            _ = try await exporter.prepareShare(full: false, start: month.start, end: last,
                                                expenses: true, incomes: false, schedules: true,
                                                password: key.value, accountID: selected.id)
        }
        try requireShareDirectory(only: [])
        let preview = try await exporter.prepareShare(full: false, start: month.start, end: last,
                                                      expenses: true, incomes: false, schedules: true,
                                                      password: key.value, accountID: selected.id)
        defer { try? FileManager.default.removeItem(at: preview.url) }
        XCTAssertFalse(preview.full)
        XCTAssertEqual(preview.counts, [.accounts: 1, .transactions: 1, .recurringItems: 1])
        let protected = try ImportSizeGuard.readBackup(preview.url)
        let data = try EncryptedExportCoder.decrypt(protected, password: key.value)
        let archive = try await db.registry.validateArchive(data)
        XCTAssertEqual(archive.purpose, .scopedScheduleExport)
        XCTAssertEqual(archive.sections.map(\.id), [.accounts, .transactions, .recurringItems])
        for section in archive.sections {
            XCTAssertEqual(section.recordCount, 1)
            let text = String(decoding: section.payload, as: UTF8.self)
            XCTAssertFalse(text.contains("PRIVATE"))
            XCTAssertFalse(text.contains(other.id.uuidString))
            switch section.id {
            case .accounts:
                let accounts = try DurabilityPayloadCoder.decode([Account].self, from: section.payload).value
                XCTAssertEqual(accounts.map(\.id), [selected.id])
                XCTAssertEqual(accounts.first?.name, "")
                XCTAssertNil(accounts.first?.maskedReference)
            case .transactions:
                let rows = try DurabilityPayloadCoder.decode([Transaction].self, from: section.payload).value
                XCTAssertEqual(rows.map(\.id), [purchase.id])
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(row.accountId, selected.id)
                XCTAssertEqual(row.amount, Money(amountMinor: 3_125, currency: .omr))
                XCTAssertEqual(row.originalAmount, Money(amountMinor: 810, currency: .usd))
                XCTAssertNil(row.rawMessage)
                XCTAssertNil(row.note)
                XCTAssertNil(row.reference)
                XCTAssertNil(row.merchantName)
                XCTAssertTrue(row.tags.isEmpty)
            case .recurringItems:
                let items = try DurabilityPayloadCoder.decode([RecurringItem].self, from: section.payload).value
                XCTAssertEqual(items.map(\.id), [bill.id])
                XCTAssertEqual(items.first?.accountId, selected.id)
                XCTAssertEqual(items.first?.nextDueDate, last)
                XCTAssertEqual(items.first?.amount, bill.amount)
                XCTAssertEqual(items.first?.name, "")
            default:
                XCTFail("Unrequested archive domain")
            }
        }
        try requireShareDirectory(only: [preview.url.lastPathComponent])
        let created = try XCTUnwrap(try preview.url.resourceValues(forKeys: [.creationDateKey]).creationDate)
        LocalDataExportService.expireTemporaryExports(now: created.addingTimeInterval(3_599))
        try requireShareDirectory(only: [preview.url.lastPathComponent])
        LocalDataExportService.expireTemporaryExports(now: created.addingTimeInterval(3_601))
        try requireShareDirectory(only: [])
    }

    func testBACKUP_DestinationAndPickedFileRestoreIdenticalDomainsAfterReload() async throws {
        let source = try location()
        let destination = FileBackupDestination(url: source.backup)
        let key = FixtureKey()
        let account = Account(name: "Fixture", type: .debit, currency: .omr)
        let row = try purchase(account, on: Date(timeIntervalSince1970: 1_768_478_400))
        let bill = RecurringItem(name: "Bill", amount: row.amount, frequency: .monthly,
                                 accountId: account.id, nextDueDate: row.date)
        let home = Household(name: "Fixture")
        let expected: DurabilityArchive
        do {
            let db = try open(source)
            try await db.accounts.insert(account)
            try await db.rows.insertManual(row, expectedAccount: account)
            XCTAssertTrue(db.recurring.upsert(bill))
            XCTAssertTrue(db.sharing.upsertHousehold(home))
            let service = BackupService(transactions: db.rows, accounts: db.accounts, destination: destination,
                                        keyProvider: key, durabilityRegistry: db.registry)
            expected = try await db.registry.verifiedSource()
            try await service.backUp()
        }
        XCTAssertEqual(expected.sections.map(\.id), DurabilityDomainID.allCases)
        let stored = try await destination.read()
        let bytes = try XCTUnwrap(stored)
        let automatic = try location()
        let picked = try location()
        for target in [automatic, picked] {
            do {
                let db = try open(target)
                let service = BackupService(transactions: db.rows, accounts: db.accounts, destination: destination,
                                            keyProvider: key, durabilityRegistry: db.registry)
                let plan: ReviewedRestore
                if target.suite == automatic.suite {
                    plan = try await service.reviewRestore(bytes)
                } else {
                    let file = try await service.readPickedBackup(source.backup)
                    XCTAssertEqual(file, bytes)
                    do {
                        _ = try await service.reviewRestore(file, password: UUID().uuidString)
                        XCTFail("Wrong password authorized a restore")
                    } catch BackupError.wrongPassword {}
                    plan = try await service.reviewRestore(file, password: key.value)
                }
                XCTAssertEqual(plan.purpose, .recoverySnapshot)
                XCTAssertEqual(plan.domains.map(\.id), DurabilityDomainID.allCases)
                XCTAssertTrue(plan.domains.allSatisfy { $0.incoming != nil && $0.rejected == 0 })
                try await assertCancelled { try await service.applyReviewed(plan) }
                let before = try await db.rows.fetchAll()
                let beforeAccounts = try await db.accounts.fetchAll(includeArchived: true)
                XCTAssertTrue(before.isEmpty && beforeAccounts.isEmpty)
                XCTAssertTrue(db.sharing.households.isEmpty && db.recurring.items.isEmpty)
                try await service.applyReviewed(plan)
                XCTAssertTrue(db.defaults.synchronize())
            }
            // Use the same fresh-store barrier as AppEnvironment. An in-memory
            // replay is never sufficient to clear a pending recovery journal.
            var reopened = try open(target)
            var recovery = try await reopened.registry.recoverInterruptedRestore()
            for _ in 1..<3 where recovery == .requiresFreshVerification {
                reopened = try open(target)
                recovery = try await reopened.registry.recoverInterruptedRestore()
            }
            XCTAssertEqual(recovery, .verified)
            let verifiedAgain = try await reopened.registry.recoverInterruptedRestore()
            XCTAssertEqual(verifiedAgain, .none)
            let matches = try await reopened.registry.matchesCurrentState(expected)
            XCTAssertTrue(matches, "Every restored section must match the original ledger")
            let accounts = try await reopened.accounts.fetchAll(includeArchived: true)
            let rows = try await reopened.rows.fetchAll()
            XCTAssertEqual(accounts, [account])
            XCTAssertEqual(rows.map(\.id), [row.id])
            XCTAssertEqual(rows.first?.accountId, account.id)
            XCTAssertEqual(rows.first?.amount, Money(amountMinor: 3_125, currency: .omr))
            XCTAssertEqual(rows.first?.originalAmount, Money(amountMinor: 810, currency: .usd))
            XCTAssertEqual(reopened.recurring.items, [bill])
            XCTAssertEqual(reopened.sharing.households, [home])
        }
    }

    private func statementSelection(existing: [Transaction], account: Account, inbox: UUID) throws -> StatementImportSelection {
        func cell(_ text: String, _ x: Double, _ y: Double) -> OCRLine {
            OCRLine(text: text, boundingBox: CGRect(x: x - 0.025, y: y, width: 0.05, height: 0.014), confidence: 1)
        }
        let columns = [0.08, 0.21, 0.37, 0.62, 0.76, 0.91]
        func line(_ values: [String], y: Double) -> [OCRLine] {
            zip(values, columns).compactMap { text, x in text.isEmpty ? nil : cell(text, x, y) }
        }
        var page = [cell("OMR", 0.86, 0.89)]
        page += line(["Post Date", "Value Date", "Narration", "Debit", "Credit", "Balance"], y: 0.76)
        page += line(["02/12/2026", "02/12/2026", "CREDIT", "", "125.000", "140.000"], y: 0.63)
        page += line(["02/12/2026", "02/12/2026", "CARD FEE", "1.000", "", "139.000"], y: 0.59)
        let candidates = try StatementTextParser.parseOMRBankTable(pages: [page])
        XCTAssertEqual(candidates.map(\.canImport), [false, true])
        let candidate = try XCTUnwrap(candidates.last)
        let reference = "statement:synthetic:1"
        let index = try StatementCandidateIndex(transactions: existing, accountId: account.id, inboxId: inbox)
        let reviewed = try index.review(candidate, reference: reference)
        XCTAssertEqual(reviewed, .possible([]))
        return StatementImportSelection(candidate: candidate, reference: reference, reviewedMatches: reviewed.possibleMatches)
    }

    func testIMPORT_CancelReplayAndReopenCSVStatementAndReceipt() async throws {
        let disk = try location()
        let account = Account(name: "Fixture", type: .debit, currency: .omr)
        let inbox = IngestionComposition.unassignedAccountId
        let csv = "Date,Amount,Type,Merchant\n2026-06-01,3.125,debit,Synthetic"
        let importer = CSVImporter()
        let csvID: UUID
        do {
            let db = try open(disk)
            try await db.accounts.insert(account)
            try await assertCancelled {
                _ = try importer.makePreview(csvText: csv, account: account)
            }
            let cancelled = try await db.rows.fetchAll()
            XCTAssertTrue(cancelled.isEmpty)
            let preview = try await importer.makePreviewOffMain(csvText: csv, account: account)
            csvID = try XCTUnwrap(preview.transactionsToImport.first?.id)
            let summary = try await importer.commit(preview, into: db.rows)
            XCTAssertEqual(summary.imported, 1)
        }
        let selection: StatementImportSelection
        do {
            let db = try open(disk)
            let stored = try await db.rows.fetchAll()
            XCTAssertEqual(stored.map(\.id), [csvID])
            let retry = try await importer.makePreviewOffMain(csvText: csv, account: account, existing: stored)
            let summary = try await importer.commit(retry, into: db.rows)
            XCTAssertEqual(summary.imported, 0)
            XCTAssertEqual(summary.skippedDuplicates, 1)
            selection = try statementSelection(existing: stored, account: account, inbox: inbox)
            try await assertCancelled {
                _ = try await db.rows.importStatement([selection], accountId: account.id, inboxId: inbox)
            }
            let cancelled = try await db.rows.fetchAll()
            XCTAssertEqual(cancelled.map(\.id), [csvID])
            let result = try await db.rows.importStatement([selection], accountId: account.id, inboxId: inbox)
            XCTAssertEqual(result.outcomes, [.inserted])
        }
        let statementID: UUID
        let draft: ReceiptDecisionService.Draft
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 12))
        }
        let photo = disk.directory.appendingPathComponent("synthetic.jpg")
        do {
            let db = try open(disk)
            let stored = try await db.rows.fetchAll()
            statementID = try XCTUnwrap(stored.first { $0.reference == selection.reference }?.id)
            let retry = try await db.rows.importStatement([selection], accountId: account.id, inboxId: inbox)
            XCTAssertEqual(retry.outcomes, [.recorded])
            let receipt = ReceiptDecisionService(transactions: db.rows, accounts: db.accounts, savePhoto: { _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            })
            let lines = [
                OCRLine(text: "Synthetic", boundingBox: CGRect(x: 0, y: 0.8, width: 1, height: 0.1), confidence: 1),
                OCRLine(text: "TOTAL 12.750", boundingBox: CGRect(x: 0, y: 0.1, width: 1, height: 0.1), confidence: 1)
            ]
            let outcome = try XCTUnwrap(ReceiptTextParser.parse(lines: lines, source: .receiptScan))
            draft = try await receipt.prepare(outcome: outcome)
            XCTAssertTrue(draft.matches.isEmpty)
            try await assertCancelled {
                _ = try await receipt.commit(draft, decision: .purchase(account.id), image: image)
            }
            let cancelled = try await db.rows.fetchAll()
            XCTAssertEqual(Set(cancelled.map(\.id)), [csvID, statementID])
            do {
                _ = try await receipt.commit(draft, decision: .purchase(account.id), image: image)
                XCTFail("Photo write failure was swallowed")
            } catch ReceiptDecisionService.Failure.photoSave {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: photo.path))
        }
        do {
            let db = try open(disk)
            let partial = try await db.rows.fetch(id: draft.id)
            XCTAssertEqual(partial?.amount, Money(amountMinor: 12_750, currency: .omr))
            let retry = ReceiptDecisionService(transactions: db.rows, accounts: db.accounts, savePhoto: { image, id in
                XCTAssertEqual(id, draft.id)
                try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: photo, options: .atomic)
            })
            let id = try await retry.commit(draft, decision: .purchase(account.id), image: image)
            XCTAssertEqual(id, draft.id)
        }
        let final = try await open(disk).rows.fetchAll()
        XCTAssertEqual(final.count, 3)
        XCTAssertTrue(final.allSatisfy { $0.accountId == account.id && $0.direction == .debit })
        for (id, amount) in [(csvID, 3_125), (statementID, 1_000), (draft.id, 12_750)] {
            XCTAssertEqual(final.first { $0.id == id }?.amount, Money(amountMinor: Int64(amount), currency: .omr))
        }
        XCTAssertNotNil(UIImage(data: try Data(contentsOf: photo)))
    }

    func testSEARCH_ArabicVariantsAndDigitsReplaceAnInFlightPage() async throws {
        let disk = try location()
        let first = Account(name: "First", type: .debit, currency: .omr)
        let second = Account(name: "Second", type: .debit, currency: .omr)
        let day = Date(timeIntervalSince1970: 1_768_478_400)
        let merchant = "مَـقْهَى الأَمَانَة Cafe ١٢"
        func row(_ account: Account, _ name: String, offset: Int) -> Transaction {
            Transaction(accountId: account.id, amount: Money(amountMinor: 3_125, currency: .omr),
                        direction: .debit, date: day.addingTimeInterval(TimeInterval(offset)),
                        merchantName: name, rawMessage: "private-only")
        }
        let old = (0..<(TransactionListViewModel.pageSize + 1)).map { row(first, merchant, offset: $0) }
        let wanted = row(second, merchant, offset: 1)
        let embedded = row(second, "س" + merchant, offset: 2)
        do {
            let db = try open(disk)
            try await db.accounts.insert(first)
            try await db.accounts.insert(second)
            try await db.rows.insert(old + [wanted, embedded])
        }
        let db = try open(disk)
        let started = expectation(description: "Read second page using the old cursor")
        var held: CheckedContinuation<Void, Never>?
        let prior = TransactionListStoreFilter(searchText: "٣٫١٢٥", chips: [.account(first.id)])
        let model = TransactionListViewModel(
            accounts: [first, second],
            fetchTransactions: { XCTFail("Search bypassed paging"); return [] },
            fetchPage: { cursor, limit, filter in
                let page = try await db.rows.fetch(query: filter.query(after: cursor, limit: limit))
                if cursor != nil && filter == prior {
                    XCTAssertEqual(page.map(\.id), [old[0].id])
                    try Task.checkCancellation()
                    await withCheckedContinuation { held = $0; started.fulfill() }
                }
                return page
            },
            readRevision: {
                let token = await db.rows.checkpointIdentity()
                return TransactionListRevision(storeUUID: token.storeUUID, epoch: token.epoch)
            },
            resolver: MerchantAliasResolver(aliases: [])
        )
        let initial = await model.load(storeFilter: prior)
        XCTAssertEqual(initial, .advanced)
        XCTAssertEqual(model.rows.map(\.id), old.reversed().dropLast().map(\.id))
        let pending = Task { await model.loadNextPage() }
        await fulfillment(of: [started], timeout: 5)
        defer { held?.resume() }
        guard held != nil else { pending.cancel(); return XCTFail("Next page did not suspend") }
        let latest = TransactionListStoreFilter(searchText: "مقهي الامانه cafe 12", chips: [.expense, .account(second.id)])
        let outcome = await model.load(storeFilter: latest)
        XCTAssertEqual(outcome, .exhausted)
        XCTAssertEqual(model.rows.map(\.id), [wanted.id])
        held?.resume()
        held = nil
        let stale = await pending.value
        XCTAssertEqual(stale, .cancelled)
        XCTAssertEqual(model.filter, latest)
        XCTAssertEqual(model.rows.map(\.id), [wanted.id])
        XCTAssertEqual(model.rows.first?.merchant, merchant)
        XCTAssertEqual(model.sections.flatMap(\.rows).map(\.id), [wanted.id])
        XCTAssertNil(model.transaction(id: old[0].id))
        XCTAssertNil(model.transaction(id: old[1].id))
        XCTAssertEqual(model.transaction(id: wanted.id), wanted)
        XCTAssertFalse(model.hasMore)
        XCTAssertFalse(model.isPaging)
        XCTAssertFalse(model.loadFailed)
        await model.load(storeFilter: .init(searchText: "private-only", chips: [.account(second.id)]))
        XCTAssertTrue(model.rows.isEmpty)
    }
}
