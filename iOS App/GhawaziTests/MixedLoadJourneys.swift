// Focused, serial run only. Add -D GHAWAZI_MIXED_LOAD to OTHER_SWIFT_FLAGS and
// select GhawaziTests/MixedLoadJourneys on an isolated test host. No CI discovery.
#if GHAWAZI_MIXED_LOAD
import Darwin
import SwiftData
import XCTest
@testable import Ghawazi

@MainActor
final class MixedLoadJourneys: XCTestCase {
    private func isolated(_ run: (URL, UserDefaults) async throws -> Void) async throws {
        let suite = "mixed-load.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let mutation = TransactionStore.mutationStateFileURLOverride
        let checkpoint = BalanceCheckpointStore.fileURLOverride
        TransactionStore.mutationStateFileURLOverride = directory.appendingPathComponent("epoch")
        BalanceCheckpointStore.fileURLOverride = directory.appendingPathComponent("checkpoint")
        defer {
            TransactionStore.mutationStateFileURLOverride = mutation
            BalanceCheckpointStore.fileURLOverride = checkpoint
            defaults.removePersistentDomain(forName: suite)
            XCTAssertNoThrow(try FileManager.default.removeItem(at: directory))
        }
        #if DEBUG
        let ledger = BalanceLedgerStore.fileURLOverride
        BalanceLedgerStore.fileURLOverride = directory.appendingPathComponent("anchors")
        defer { BalanceLedgerStore.fileURLOverride = ledger }
        #else
        guard !FileManager.default.fileExists(atPath: BalanceLedgerStore.defaultFileURL.path) else {
            return XCTFail("Requires a clean test host without balance anchors")
        }
        #endif
        try await run(directory, defaults)
    }

    private struct EphemeralKey: BackupKeyProviding {
        let value = UUID().uuidString
        func passphrase() throws -> String { value }
    }

    // Inject the workload exactly between the two production reads, without
    // holding a write lease, guessing a delay, or changing either payload.
    private actor InterleavedExport: DurabilityDomainAdapter {
        nonisolated let descriptor: DurabilityDomainDescriptor
        let base: any DurabilityDomainAdapter
        let run: @MainActor @Sendable () async throws -> [Int: UUID]
        private(set) var receipts: [Int: UUID]?
        private(set) var reads = 0

        init(
            _ base: any DurabilityDomainAdapter,
            run: @escaping @MainActor @Sendable () async throws -> [Int: UUID]
        ) {
            self.base = base
            self.descriptor = base.descriptor
            self.run = run
        }

        func exportPayload() async throws -> Data {
            let payload = try await base.exportPayload()
            reads += 1
            if reads == 1 { receipts = try await run() }
            return payload
        }

        func validateImport(_ payload: Data) async throws { try await base.validateImport(payload) }
        func replaceAll(with payload: Data) async throws { try await base.replaceAll(with: payload) }
    }

    private func database(_ url: URL) throws -> ModelContainer {
        try ModelContainer(
            for: Schema([AccountDTO.self, TransactionDTO.self]),
            configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
    }

    private func registry(
        _ rows: TransactionStore, _ accounts: AccountStore,
        _ defaults: UserDefaults
    ) throws -> DurabilityDomainRegistry {
        try DurabilityDomainRegistry(
            transactions: rows, accounts: accounts,
            islamicFinance: IslamicFinanceStore(defaults: defaults),
            nisabSettings: NisabSettingsStore(defaults: defaults), goals: GoalStore(defaults: defaults),
            recurringItems: RecurringStore(defaults: defaults), liabilities: LiabilityStore(defaults: defaults),
            sharing: SharingStore(defaults: defaults), recurringEnvelopes: RecurringEnvelopeStore(defaults: defaults),
            manualAssets: ManualAssetStore(defaults: defaults), budgets: BudgetStore(defaults: defaults),
            salary: SalaryStore(defaults: defaults)
        )
    }

    private func queue(_ rows: TransactionStore, _ account: Account) -> ReviewQueueViewModel {
        ReviewQueueViewModel(repository: rows, accounts: [account], resolver: MerchantAliasResolver(aliases: []))
    }

    private func ingest(_ rows: TransactionStore, _ account: Account, line: StartLine? = nil) -> IngestionService {
        IngestionService(
            parser: ParsingEngine(templates: [BankMuscatTemplate()]),
            repository: rows, resolveAccountId: { _ in account.id },
            ensureAccountExists: { _ in
                // First async callback after the journal commit and reconciliation.
                // An upper bound on time to persistence, never an fsync timestamp.
                await line?.recordCommit(at: DispatchTime.now().uptimeNanoseconds)
            })
    }

    private nonisolated static func message(_ operation: Int) -> String {
        "Bank Muscat: Your account XXXXXX0000 has been debited OMR \(operation + 1).125 "
            + "at SYNTHETIC STORE on 18/06/2026 13:45."
    }

    private nonisolated static func amount(_ operation: Int) -> Money {
        Money(amountMinor: Int64(operation + 1) * 1_000 + 125, currency: .omr)
    }

    // All entrants reach this point before any one of them starts ingestion.
    private actor StartLine {
        let participants: Int
        private var waiting: [CheckedContinuation<UInt64, Never>] = []
        private var start: UInt64 = 0
        private(set) var commits: [UInt64] = []

        init(participants: Int) { self.participants = participants }

        func enter() async -> UInt64 {
            if waiting.count + 1 == participants {
                start = DispatchTime.now().uptimeNanoseconds
                for waiter in waiting { waiter.resume(returning: start) }
                waiting.removeAll()
                return start
            }
            return await withCheckedContinuation { waiting.append($0) }
        }

        func recordCommit(at time: UInt64) { commits.append(time - start) }
    }

    private struct Attempt: Sendable {
        let operation: Int
        let outcome: IngestionService.Outcome
        let duration: UInt64
    }

    private func burst(
        _ rows: TransactionStore, account: Account, pending: [Transaction],
        defaults: UserDefaults
    ) async throws -> [Int: UUID] {
        let attempts = 100
        let line = StartLine(participants: attempts + 1)
        let writers = [
            ingest(rows, account, line: line),
            ingest(TransactionStore(modelContainer: rows.modelContainer), account, line: line),
        ]
        let review = queue(rows, account)
        await review.load()
        XCTAssertFalse(review.loadFailed)
        XCTAssertEqual(review.pendingCount, 500)
        XCTAssertTrue(review.rows.map(\.id) == pending.prefix(50).map(\.id))
        var snapshot: [Transaction] = []
        var previous = Set(pending.map(\.id))
        let home = HomeViewModel(
            fetchAccounts: { [account] },
            fetchTransactions: {
                snapshot = try await rows.fetchAll()
                return snapshot
            }, defaults: defaults)
        var stored: [Int: UUID] = [:]
        var duplicates: [Int] = []
        var timings: [UInt64] = []
        try await withThrowingTaskGroup(of: Attempt.self) { group in
            // 80 distinct debits. The other writer retries the first 20 concurrently.
            for index in 0..<attempts {
                let writer = writers[index < 80 ? index % 2 : 1 - index % 2]
                let operation = index % 80
                group.addTask {
                    let start = await line.enter()
                    let outcome = try await writer.ingest(rawMessage: Self.message(operation), senderId: "BankMuscat")
                    return Attempt(
                        operation: operation, outcome: outcome,
                        duration: DispatchTime.now().uptimeNanoseconds - start)
                }
            }
            _ = await line.enter()
            for page in 0..<2 {
                for row in pending[(page * 50)..<(page * 50 + 50)] { review.skip(id: row.id) }
                XCTAssertTrue(review.rows.isEmpty)
                await review.load()
                XCTAssertFalse(review.loadFailed)
                let hidden = (page + 1) * 50
                XCTAssertEqual(review.pendingCount, 500 - hidden)
                XCTAssertTrue(review.rows.map(\.id) == pending.dropFirst(hidden).prefix(50).map(\.id))
                await home.load()
                XCTAssertFalse(home.loadFailed)
                XCTAssertTrue((500...580).contains(home.loadedTransactionCount))
                XCTAssertEqual(home.loadedTransactionCount, snapshot.count)
                let current = Set(snapshot.map(\.id))
                XCTAssertEqual(current.count, snapshot.count)
                XCTAssertTrue(previous.isSubset(of: current))
                previous = current
                let total = snapshot.reduce(Int64(0)) { $0 - $1.amount.amountMinor }
                XCTAssertTrue(home.balance.totals == [Money(amountMinor: total, currency: .omr)])
                home.select(.account(account.id))
                let scoped = home.balance
                home.select(.combinedAll)
                XCTAssertTrue(home.balance == scoped)
            }
            for _ in 0..<7 { await review.loadMore() }
            XCTAssertFalse(review.loadFailed)
            XCTAssertEqual(review.remainingCount, 0)
            XCTAssertTrue(review.rows.map(\.id) == pending.dropFirst(100).map(\.id))
            for try await attempt in group {
                timings.append(attempt.duration)
                switch attempt.outcome {
                case .stored(let tx):
                    XCTAssertTrue(tx.amount == Self.amount(attempt.operation) && tx.accountId == account.id)
                    XCTAssertTrue(tx.direction == .debit && tx.status == .posted)
                    let prior = stored.updateValue(tx.id, forKey: attempt.operation)
                    XCTAssertNil(prior)
                case .duplicate: duplicates.append(attempt.operation)
                default: XCTFail("Unexpected capture outcome")
                }
            }
        }
        XCTAssertEqual(timings.count, 100)
        let commits = await line.commits
        XCTAssertEqual(commits.count, 80)
        XCTAssertTrue(duplicates.sorted() == Array(0..<20))
        XCTAssertTrue(Set(stored.keys) == Set(0..<80))
        XCTAssertEqual(Set(stored.values).count, 80)
        await home.load()
        XCTAssertFalse(home.loadFailed)
        XCTAssertEqual(home.loadedTransactionCount, 580)
        XCTAssertTrue(Set(snapshot.map(\.id)) == Set(pending.map(\.id)).union(stored.values))
        // 500 × 1 rial plus 1…80 rials plus 80 × 125 baisa.
        XCTAssertTrue(home.balance.amount(in: .omr) == Money(amountMinor: -3_750_000, currency: .omr))
        summarize("capturePostCommit", commits)
        summarize("captureEndToEnd", timings)
        return stored
    }

    func testMIXED_ConcurrentForwardsSnoozesAndBackupSurviveReopen() async throws {
        guard !TransactionLandedEventStore.isEnabled() else {
            return XCTFail("Requires an isolated test host with automation events off")
        }
        try await isolated { directory, defaults in
            let url = directory.appendingPathComponent("ledger.store")
            let account = Account(name: "Fixture", type: .debit, currency: .omr)
            let pending = (0..<500).map { index -> Transaction in
                let date = Date(timeIntervalSince1970: 1_700_000_000 - Double(index))
                return Transaction(
                    accountId: account.id, amount: Money(amountMinor: 1_000, currency: .omr),
                    direction: .debit, date: date, confidence: .low, createdAt: date)
            }
            let destination = FileBackupDestination(url: directory.appendingPathComponent("backup"))
            let key = EphemeralKey()
            let receipts: [Int: UUID]
            do {
                let db = try database(url)
                let accounts = AccountStore(modelContainer: db)
                let rows = TransactionStore(modelContainer: db)
                try await accounts.insert(account)
                try await rows.insert(pending)
                let domains = try registry(rows, accounts, defaults)
                var adapters = domains.adapters
                let index = try XCTUnwrap(adapters.firstIndex { $0.descriptor.id == .transactions })
                let overlap = InterleavedExport(adapters[index]) {
                    try await self.burst(rows, account: account, pending: pending, defaults: defaults)
                }
                adapters[index] = overlap
                let backup = BackupService(
                    transactions: rows, accounts: accounts, destination: destination,
                    keyProvider: key, durabilityRegistry: try DurabilityDomainRegistry(adapters: adapters))
                do {
                    _ = try await backup.backUp()
                    XCTFail("Stale snapshot was accepted")
                } catch DurabilityArchiveError.restoreVerificationFailed {}
                let reads = await overlap.reads
                let saved = await overlap.receipts
                XCTAssertEqual(reads, 2)
                receipts = try XCTUnwrap(saved)
                XCTAssertFalse(FileManager.default.fileExists(atPath: destination.url.path))
                _ = try await backup.backUp()
            }

            let reopened = try database(url)
            let rows = TransactionStore(modelContainer: reopened)
            let accounts = AccountStore(modelContainer: reopened)
            let before = try await rows.fetchAll()
            let replay = ingest(rows, account)
            for operation in 0..<80 {
                let outcome = try await replay.ingest(rawMessage: Self.message(operation), senderId: "BankMuscat")
                XCTAssertTrue(outcome == .duplicate)
            }
            let final = try await rows.fetchAll()
            XCTAssertTrue(before == final)
            XCTAssertEqual(final.count, 580)
            XCTAssertEqual(Set(final.map(\.id)).count, 580)
            let byID = Dictionary(grouping: final, by: \.id)
            for operation in 0..<80 {
                let id = try XCTUnwrap(receipts[operation])
                let tx = try XCTUnwrap(byID[id]?.first)
                XCTAssertTrue(tx.accountId == account.id && tx.amount == Self.amount(operation))
                XCTAssertTrue(tx.direction == .debit && tx.status == .posted && tx.confidence.level != .low)
            }
            let fresh = queue(rows, account)
            await fresh.load()
            for _ in 0..<9 { await fresh.loadMore() }
            XCTAssertFalse(fresh.loadFailed)
            XCTAssertEqual(fresh.pendingCount, 500)
            XCTAssertTrue(fresh.rows.map(\.id) == pending.map(\.id))
            XCTAssertTrue(pending.allSatisfy { byID[$0.id]?.first == $0 })

            let encrypted = try await destination.read()
            let data = try EncryptedExportCoder.decrypt(XCTUnwrap(encrypted), password: key.passphrase())
            let domains = try registry(rows, accounts, defaults)
            let archive = try await domains.validateArchive(data)
            XCTAssertEqual(archive.purpose, .recoverySnapshot)
            let section = try XCTUnwrap(archive.sections.first { $0.id == .transactions })
            let archived = try DurabilityPayloadCoder.decode([Transaction].self, from: section.payload)
            XCTAssertEqual(archived.recordCount, 580)
            XCTAssertTrue(Set(archived.value) == Set(final))
            let accountSection = try XCTUnwrap(archive.sections.first { $0.id == .accounts })
            let archivedAccounts = try DurabilityPayloadCoder.decode([Account].self, from: accountSection.payload)
            let local = try await accounts.fetchAll(includeArchived: true)
            XCTAssertTrue(archivedAccounts.value == local && local.map(\.id) == [account.id])
        }
    }

    // MARK: - Warm view-model scaling, excluding SwiftData reads and view rendering

    func testSCALE_HomeAndReports1000() async throws { try await measureLedger(1_000) }
    func testSCALE_HomeAndReports10000() async throws { try await measureLedger(10_000) }
    func testSCALE_HomeAndReports50000() async throws { try await measureLedger(50_000) }

    private struct Ledger {
        let accounts: [Account]
        let categories: [Ghawazi.Category]
        let rows: [Transaction]
        var balances: [UUID: Int64] = [:]
        var spend: [UUID] = []
        var income: Int64 = 0
        var daySpend: Int64 = 0
        var dayCount = 0
        var monthSpend: Int64 = 0
        var monthCount = 0
        var monthIncome: Int64 = 0
        var byAccount: Set<AccountSpend> = []
        var byCategory: Set<CategorySpend> = []
        var weekly: [Date: Int64] = [:]
        var monthly: [Date: Int64] = [:]

        // Independent oracle from fixture attributes. No production movement,
        // conversion, grouping or signed-amount helpers participate.
        init(size: Int, now: Date, calendar: Calendar) throws {
            func id(_ n: Int) -> UUID {
                UUID(uuidString: String(format: "ACCE5500-0000-0000-0000-%012d", n))!
            }
            accounts = (0..<100).map {
                Account(
                    id: id(200_000 + $0), name: "Fixture \($0)",
                    type: $0.isMultiple(of: 5) ? .cash : .debit, currency: .omr)
            }
            categories = (0..<12).map {
                Ghawazi.Category(id: id(300_000 + $0), nameEn: "Group \($0)", nameAr: "قسم \($0)", direction: .expense)
            }
            let usd = Currency(code: "USD", minorUnitScale: 2)
            var ledger: [Transaction] = []
            ledger.reserveCapacity(size)
            var accountGroups: [UUID: [Int64]] = [:]
            var categoryGroups: [UUID: [Int64]] = [:]
            for i in 0..<size {
                let account = accounts[i % 100]
                let category = categories[i % 12]
                let pair = i / 2
                let transfer = pair.isMultiple(of: 17)
                let credit = transfer ? !i.isMultiple(of: 2) : i.isMultiple(of: 7)
                let declined = !transfer && i.isMultiple(of: 13)
                let foreign = !transfer && !declined && i.isMultiple(of: 23)
                let excluded = transfer || i.isMultiple(of: 29)
                let minor = Int64(500 + ((transfer ? pair : i) * 137) % 27_000)
                // Date ties across accounts, two years of daily purchases and
                // one sparse historic tail. Jan 31 noon is our fixed clock.
                let age = i >= size - 2 ? 18_262 : max(0, pair - size / 100) * 730 / (size / 2)
                let date = now.addingTimeInterval(-Double(age * 86_400))
                let transaction = Transaction(
                    id: id(size - i), accountId: account.id,
                    amount: Money(amountMinor: minor, currency: foreign ? usd : .omr),
                    direction: credit ? .credit : .debit, date: date,
                    merchantName: i.isMultiple(of: 3) ? "متجر \((i / 3) % 120)" : "Shop \(i % 180)",
                    categoryId: credit || transfer ? nil : category.id,
                    confidence: foreign || i.isMultiple(of: 11) ? .low : .high,
                    status: declined ? .declined : .posted, excludedFromReports: excluded,
                    linkedTransferId: transfer ? id(size - (i ^ 1)) : nil, createdAt: date
                )
                ledger.append(transaction)
                if declined || foreign { continue }
                balances[account.id, default: 0] += credit ? minor : -minor
                if excluded { continue }
                if credit {
                    income += minor
                    if age < 31 { monthIncome += minor }
                    continue
                }
                spend.append(transaction.id)
                accountGroups[account.id, default: []].append(minor)
                categoryGroups[category.id, default: []].append(minor)
                let week = try XCTUnwrap(calendar.dateInterval(of: .weekOfYear, for: date)?.start)
                let month = try XCTUnwrap(calendar.dateInterval(of: .month, for: date)?.start)
                weekly[week, default: 0] += minor
                monthly[month, default: 0] += minor
                if age == 0 {
                    daySpend += minor
                    dayCount += 1
                }
                if age < 31 {
                    monthSpend += minor
                    monthCount += 1
                }
            }
            rows = ledger
            for (id, amounts) in accountGroups {
                byAccount.insert(
                    AccountSpend(
                        accountId: id, total: Money(amountMinor: amounts.reduce(0, +), currency: .omr),
                        count: amounts.count))
            }
            for (id, amounts) in categoryGroups {
                byCategory.insert(
                    CategorySpend(
                        categoryId: id, total: Money(amountMinor: amounts.reduce(0, +), currency: .omr),
                        count: amounts.count))
            }
        }
    }

    private func checkReport(_ model: ReportsViewModel, _ fixture: Ledger, weekly: Bool) throws {
        XCTAssertTrue(model.hasLoaded && !model.loadFailed && !model.updating && model.result.unresolved)
        let report = try XCTUnwrap(model.report)
        let buckets = weekly ? fixture.weekly : fixture.monthly
        XCTAssertEqual(report.period, weekly ? .weekly : .monthly)
        XCTAssertTrue(report.total == Money(amountMinor: buckets.values.reduce(0, +), currency: .omr))
        XCTAssertTrue(model.result.nativeInflow == Money(amountMinor: fixture.income, currency: .omr))
        XCTAssertTrue(model.currentSpend.map(\.id) == fixture.spend)
        XCTAssertEqual(model.accountBreakdown.count, fixture.byAccount.count)
        XCTAssertTrue(Set(model.accountBreakdown) == fixture.byAccount)
        XCTAssertEqual(model.categoryBreakdown.count, fixture.byCategory.count)
        XCTAssertTrue(Set(model.categoryBreakdown) == fixture.byCategory)
        let active = report.buckets.filter { $0.total.amountMinor != 0 }
        XCTAssertEqual(active.count, buckets.count)
        XCTAssertTrue(active.map(\.start) == buckets.keys.sorted())
        XCTAssertTrue(active.allSatisfy { buckets[$0.start] == $0.total.amountMinor })
    }

    private func measureLedger(_ size: Int) async throws {
        try await isolated { _, defaults in
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Muscat"))
            calendar.firstWeekday = 1
            let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 1, day: 31, hour: 12)))
            let fixture = try Ledger(size: size, now: now, calendar: calendar)
            XCTAssertEqual(fixture.balances.count, 100)
            XCTAssertGreaterThan(fixture.dayCount, 0)
            let balance = Money(amountMinor: fixture.balances.values.reduce(0, +), currency: .omr)
            let today = TodaySpend(
                totals: [Money(amountMinor: fixture.daySpend, currency: .omr)], count: fixture.dayCount)
            let month = MonthTotals(
                spent: [Money(amountMinor: fixture.monthSpend, currency: .omr)],
                net: [Money(amountMinor: fixture.monthIncome - fixture.monthSpend, currency: .omr)],
                spentCount: fixture.monthCount)
            var homeReads = 0
            var reportReads = 0
            let home = HomeViewModel(
                fetchAccounts: { fixture.accounts },
                fetchTransactions: {
                    homeReads += 1
                    return fixture.rows
                }, categories: fixture.categories, now: { now }, calendar: calendar, defaults: defaults)
            let reports = ReportsViewModel(
                fetchTransactions: {
                    reportReads += 1
                    return fixture.rows
                }, calendar: calendar, now: { now }, categories: fixture.categories, accounts: fixture.accounts)
            let start = DispatchTime.now().uptimeNanoseconds
            await reports.load()
            let first = DispatchTime.now().uptimeNanoseconds - start
            try checkReport(reports, fixture, weekly: false)
            print("MixedLoad rows=\(size) accounts=100 firstReportNS=\(first)")
            var before = rusage()
            XCTAssertEqual(getrusage(RUSAGE_SELF, &before), 0)
            var loads: [UInt64] = []
            var scopes: [UInt64] = []
            var changes: [UInt64] = []
            for iteration in 0..<35 {
                let loadStart = DispatchTime.now().uptimeNanoseconds
                await home.load()
                let loadNS = DispatchTime.now().uptimeNanoseconds - loadStart
                XCTAssertTrue(home.hasLoaded && !home.loadFailed)
                XCTAssertEqual(home.loadedTransactionCount, size)
                XCTAssertEqual(home.accounts.count, 100)
                XCTAssertTrue(home.balance.totals == [balance] && home.todaySpend == today && home.monthTotals == month)
                let id = fixture.accounts[(iteration * 17) % 100].id
                let scopeStart = DispatchTime.now().uptimeNanoseconds
                home.select(.account(id))
                let scopeNS = DispatchTime.now().uptimeNanoseconds - scopeStart
                let expected = try XCTUnwrap(fixture.balances[id])
                XCTAssertTrue(home.balance.totals == [Money(amountMinor: expected, currency: .omr)])
                XCTAssertTrue(home.todaySpend == today && home.monthTotals == month)
                home.select(.combinedAll)
                XCTAssertTrue(home.balance.totals == [balance])

                let weekly = iteration.isMultiple(of: 2)
                let changeStart = DispatchTime.now().uptimeNanoseconds
                reports.select(scope: weekly ? .weekly : .monthly)
                await reports.waitForReport()
                let changeNS = DispatchTime.now().uptimeNanoseconds - changeStart
                try checkReport(reports, fixture, weekly: weekly)
                XCTAssertEqual(reportReads, 1)
                XCTAssertEqual(homeReads, iteration + 1)
                if iteration >= 5 {
                    loads.append(loadNS)
                    scopes.append(scopeNS)
                    changes.append(changeNS)
                }
            }
            var after = rusage()
            XCTAssertEqual(getrusage(RUSAGE_SELF, &after), 0)
            func cpu(_ usage: rusage) -> Double {
                Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                    + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
            }
            print(
                "MixedLoad rows=\(size) warmups=5 homeRows=\(homeReads * size) reportRows=\(reportReads * size) "
                    + "processPeakRSS=\(after.ru_maxrss) cpuSeconds=\(cpu(after) - cpu(before)) "
                    + "blockIn=\(after.ru_inblock - before.ru_inblock) blockOut=\(after.ru_oublock - before.ru_oublock)"
            )
            for (name, samples) in [("homeLoad", loads), ("homeScope", scopes), ("reportChange", changes)] {
                XCTAssertEqual(samples.count, 30)
                summarize("\(name) rows=\(size)", samples)
            }
        }
    }

    private func summarize(_ name: String, _ samples: [UInt64]) {
        guard !samples.isEmpty else { return XCTFail("Missing workload samples") }
        let sorted = samples.sorted()
        let p50 = sorted[(sorted.count * 50 - 1) / 100]
        let p95 = sorted[(sorted.count * 95 - 1) / 100]
        print(
            "MixedLoad \(name) n=\(sorted.count) p50NS=\(p50) p95NS=\(p95) "
                + "maxNS=\(sorted[sorted.count - 1]) samplesNS=\(samples)")
    }
}
#endif
