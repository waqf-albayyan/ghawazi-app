import SwiftData
import XCTest
@testable import Ghawazi

/// The COMMON matrix in scripts/journey_evidence.py. Run once per host language.
/// These exercise the data and presentation models. Button dispatch and accessibility need UI runs.
@MainActor
final class LedgerRoleJourneys: XCTestCase {
    func testNewHOME() async throws { try await run(.new, .home) }
    func testNewENTRY() async throws { try await run(.new, .entry) }
    func testNewREVIEW() async throws { try await run(.new, .review) }
    func testNewREPORT() async throws { try await run(.new, .report) }

    func testReturningHOME() async throws { try await run(.returning, .home) }
    func testReturningENTRY() async throws { try await run(.returning, .entry) }
    func testReturningREVIEW() async throws { try await run(.returning, .review) }
    func testReturningREPORT() async throws { try await run(.returning, .report) }

    func testTrialHOME() async throws { try await run(.trial, .home) }
    func testTrialENTRY() async throws { try await run(.trial, .entry) }
    func testTrialREVIEW() async throws { try await run(.trial, .review) }
    func testTrialREPORT() async throws { try await run(.trial, .report) }

    func testReferralHOME() async throws { try await run(.referral, .home) }
    func testReferralENTRY() async throws { try await run(.referral, .entry) }
    func testReferralREVIEW() async throws { try await run(.referral, .review) }
    func testReferralREPORT() async throws { try await run(.referral, .report) }

    func testPremiumHOME() async throws { try await run(.premium, .home) }
    func testPremiumENTRY() async throws { try await run(.premium, .entry) }
    func testPremiumREVIEW() async throws { try await run(.premium, .review) }
    func testPremiumREPORT() async throws { try await run(.premium, .report) }

    func testLapsedHOME() async throws { try await run(.lapsed, .home) }
    func testLapsedENTRY() async throws { try await run(.lapsed, .entry) }
    func testLapsedREVIEW() async throws { try await run(.lapsed, .review) }
    func testLapsedREPORT() async throws { try await run(.lapsed, .report) }

    private enum Role { case new, returning, trial, referral, premium, lapsed }
    private enum Action { case home, entry, review, report }
    private enum JourneyError: Error { case datelessDebitDidNotReachReview }

    private struct ProfileProvider: ProfileClient {
        let row: ProfileWire
        func fetchProfile() async throws -> ProfileWire? { row }
        func updateEmail(_ email: String) async throws { XCTFail("Unexpected profile edit") }
        func updateImproveOptIn(_ enabled: Bool) async throws { XCTFail("Unexpected consent edit") }
    }

    /// Only the Keychain, StoreKit and remote profile/rights providers are synthetic.
    /// Keep the same evidence across ledger opens, including the expired term and old consent.
    @MainActor
    private struct Customer {
        let role: Role
        let id = UUID()
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let cache = InMemoryEntitlementCacheStore()
        let trial = InMemoryTrialStore()

        init(_ role: Role, defaults: UserDefaults) {
            self.role = role
            switch role {
            case .new: break
            case .returning:
                defaults.set(false, forKey: FeatureFlags.aiEnabledDefaultsKey)
                DashboardLayoutStore(defaults: defaults).setTab(.accounts, enabled: false)
            case .trial:
                trial.startIfNeeded(now: now.addingTimeInterval(-86_400))
                DashboardLayoutStore(defaults: defaults).setTab(.transactions, enabled: false)
            case .referral, .premium, .lapsed:
                defaults.set(true, forKey: ConsentKind.ai.defaultsKey)
            }
        }

        func resolve(defaults: UserDefaults, reopening: Bool) async throws -> EntitlementService {
            let clock = ClockHighWaterStore(defaults: defaults)
            let active = role == .premium
            let hasTerm = active || role == .lapsed
            let expiry = now.addingTimeInterval(active ? 86_400 : -86_400)
            let receipts = hasTerm
                ? [OwnedEntitlement(productID: ProductCatalog.premiumMonthly, expirationDate: expiry)] : []
            let profile = ProfileWire(
                user_id: id.uuidString, email: nil, subscription_status: hasTerm ? "premium" : "free",
                subscription_source: hasTerm ? "appstore" : nil,
                subscription_expires_at: hasTerm ? SyncDate.string(expiry) : nil,
                promoPremiumUntil: role == .referral ? SyncDate.string(now.addingTimeInterval(86_400)) : nil
            )
            let provider = role == .new || role == .trial ? nil : ProfileProvider(row: profile)
            let layout = DashboardLayoutStore(defaults: defaults).layout
            let consent = defaults.bool(forKey: ConsentKind.ai.defaultsKey)
            switch role {
            case .new:
                XCTAssertNil(defaults.object(forKey: FeatureFlags.aiEnabledDefaultsKey))
                XCTAssertTrue(FeatureFlags.persistedAIEnabled(defaults: defaults))
                XCTAssertFalse(consent)
                XCTAssertEqual(layout, .default)
                if !reopening { XCTAssertNil(cache.load()) }
            case .returning:
                XCTAssertFalse(FeatureFlags.persistedAIEnabled(defaults: defaults))
                XCTAssertEqual(layout.disabledTabs, [.accounts])
            case .trial:
                let window = try XCTUnwrap(trial.state(now: now))
                if reopening { clock.advance(now: window.end) }
                XCTAssertEqual(window.isActive(now: now, highWater: clock.highWaterMark), !reopening)
                XCTAssertEqual(layout.disabledTabs, [.transactions])
            case .referral:
                XCTAssertTrue(consent)
                let until = try XCTUnwrap(profile.promoPremiumUntil.flatMap(SyncDate.date))
                XCTAssertGreaterThan(until, now)
                XCTAssertEqual(profile.effectiveTier(now: now), .free)
            case .premium, .lapsed:
                XCTAssertEqual(profile.tier, .premium)
                XCTAssertEqual(profile.effectiveTier(now: now), active ? .premium : .free)
                XCTAssertEqual(ProductCatalog.resolve(fromOwned: receipts, now: now).tier, active ? .premium : .free)
            }

            let coordinator = EntitlementCoordinator(cache: cache, profileClient: provider,
                storeKitEntitlements: { receipts }, trial: trial, clock: clock)
            if reopening { XCTAssertEqual(coordinator.verifiedTier, active ? .premium : .free) }
            let tier = await coordinator.refresh()
            XCTAssertEqual(tier, active ? .premium : .free)
            let cached = try XCTUnwrap(cache.load())
            XCTAssertEqual(cached.tier, tier)
            XCTAssertEqual(cached.expiresAt, active ? expiry : nil)
            if provider == nil {
                XCTAssertEqual(cached.lastVerifiedAt, .distantPast)
            } else {
                XCTAssertGreaterThanOrEqual(cached.lastVerifiedAt, now)
            }
            let payload = LegacyServiceRights(userId: id, premiumExpiresAt: profile.subscription_expires_at,
                cloudAI: active, remoteDownload: hasTerm, remoteWrite: active)
            let rights = try LegacyServiceRights.validated(JSONEncoder().encode(payload), for: id)
            XCTAssertEqual(rights.remoteDownload, hasTerm)
            XCTAssertEqual(rights.canUpload(at: now), active)
            let grant = VerifiedCloudAIGrant(userID: id, premiumExpiresAt: profile.expiresAtDate,
                                             cloudAI: rights.canUseAI(at: now))
            XCTAssertEqual(grant.allows(sessionUserID: id, consent: consent, now: now), active)
            XCTAssertFalse(rights.canUpload(at: expiry))
            XCTAssertFalse(grant.allows(sessionUserID: id, consent: consent, now: expiry))
            return EntitlementService(tier: tier)
        }
    }

    private struct Ledger {
        let accounts: AccountStore
        let rows: TransactionStore
        let directory: URL

        init(at url: URL) throws {
            directory = url.deletingLastPathComponent()
            let schema = Schema([AccountDTO.self, TransactionDTO.self])
            let db = try ModelContainer(for: schema, configurations: ModelConfiguration(url: url))
            accounts = AccountStore(modelContainer: db)
            rows = TransactionStore(modelContainer: db)
        }
    }

    private let calendar = ReportingService.calendar(forTimeZone: "Asia/Muscat")
    private func day(_ month: Int, _ day: Int, hour: Int = 12) throws -> Date {
        try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour)))
    }

    private func omr(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }
    private var arabic: Bool { Locale.preferredLanguages.first?.hasPrefix("ar") == true }
    private var amountText: String { arabic ? "٣٫١٢٥" : "3.125" }
    private var alert: String { arabic ? "تم خصم 5.500 ر.ع من حسابك" : "OMR 5.500 debited from your account" }

    private func run(_ role: Role, _ action: Action) async throws {
        let suite = "LedgerRoleJourneys." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ledger.store")
        let oldMutation = TransactionStore.mutationStateFileURLOverride
        let oldCheckpoint = BalanceCheckpointStore.fileURLOverride
        let oldLedger = BalanceLedgerStore.fileURLOverride
        TransactionStore.mutationStateFileURLOverride = directory.appendingPathComponent("mutation.json")
        BalanceCheckpointStore.fileURLOverride = directory.appendingPathComponent("checkpoint.json")
        BalanceLedgerStore.fileURLOverride = directory.appendingPathComponent("balances.json")
        defer {
            TransactionStore.mutationStateFileURLOverride = oldMutation
            BalanceCheckpointStore.fileURLOverride = oldCheckpoint
            BalanceLedgerStore.fileURLOverride = oldLedger
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let customer = Customer(role, defaults: defaults)
        let mixed = action == .home || action == .report
        let opening = try day(1, 1)
        let bank = Account(name: "Bank", type: .debit, currency: .omr,
                           openingBalance: omr(mixed ? 100_000 : 80_000), openingBalanceAsOf: opening)
        let cash = Account(name: "Cash", type: .cash, currency: .omr,
                           openingBalance: mixed ? nil : omr(20_000), openingBalanceAsOf: mixed ? nil : opening)
        let purchase: Transaction
        let expected: [Transaction]
        let accounts: [Account]
        do {
            let access = try await customer.resolve(defaults: defaults, reopening: false)
            let ledger = try Ledger(at: url)
            for (index, account) in [bank, cash].enumerated() {
                XCTAssertTrue(access.evaluateAddAccount(activeAccountCount: index).isAllowed)
                try await ledger.accounts.insert(account)
            }
            var controls: [Transaction] = []
            if mixed {
                controls = try await linkWithdrawal(ledger, bank: bank, cash: cash)
            }
            if action == .review {
                guard !TransactionLandedEventStore.isEnabled() else {
                    return XCTFail("Use an isolated test host with the global automation hook off")
                }
                XCTAssertTrue(access.evaluate(.autoInput).isAllowed)
                purchase = try await correctAlert(ledger, cash: cash, defaults: defaults)
            } else {
                purchase = try await enterPurchase(ledger, cash: cash, cancelFirst: action == .entry)
            }
            if action == .report {
                let schedule = RecurringItem(name: "February bill", amount: omr(5_000), frequency: .monthly,
                    accountId: bank.id, categoryId: SampleData.catPhoneId, nextDueDate: try day(2, 1, hour: 0))
                XCTAssertTrue(RecurringStore(defaults: defaults).upsert(schedule))
                let bill = Transaction(accountId: bank.id, amount: schedule.amount, direction: .debit,
                    date: schedule.nextDueDate, merchantName: schedule.name, categoryId: schedule.categoryId)
                try await ledger.rows.insertManual(bill, expectedAccount: bank)
                controls.append(bill)
            }
            expected = controls + [purchase]
            accounts = try await ledger.accounts.fetchAll()
            XCTAssertEqual(accounts.count, action == .review ? 3 : 2)
            XCTAssertTrue(accounts.contains(bank))
            XCTAssertTrue(accounts.contains(cash))
            try await verify(ledger, expected: expected, action: action, purchase: purchase,
                             bank: bank, cash: cash, defaults: defaults, access: access)
        }

        // Nothing from the first ModelContainer crosses this boundary except domain values.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let reopened = try Ledger(at: url)
        let restored = try await reopened.accounts.fetchAll()
        XCTAssertEqual(restored.sorted { $0.id.uuidString < $1.id.uuidString },
                       accounts.sorted { $0.id.uuidString < $1.id.uuidString })
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        let access = try await customer.resolve(defaults: preferences, reopening: true)
        try await verify(reopened, expected: expected, action: action, purchase: purchase,
                         bank: bank, cash: cash, defaults: preferences, access: access)
        if action == .review {
            let retry = try await ingestion(reopened, defaults: preferences).ingest(rawMessage: alert, source: .manual)
            XCTAssertEqual(retry, .duplicate)
            try await verify(reopened, expected: expected, action: action, purchase: purchase,
                             bank: bank, cash: cash, defaults: preferences, access: access)
        }
    }

    private func linkWithdrawal(_ ledger: Ledger, bank: Account, cash: Account) async throws -> [Transaction] {
        let date = try day(1, 15, hour: 9)
        let debit = Transaction(accountId: bank.id, amount: omr(20_000), direction: .debit,
                                date: date, merchantName: "ATM withdrawal")
        let credit = Transaction(accountId: cash.id, amount: debit.amount, direction: .credit, date: date)
        let declined = Transaction(accountId: bank.id, amount: omr(7_000), direction: .debit,
                                   date: date, status: .declined)
        try await ledger.rows.insert([debit, credit, declined])
        let candidates = try await ledger.rows.fetchAll()
        let counterpart = try XCTUnwrap(TransferPairing.counterpart(for: debit, in: candidates))
        XCTAssertEqual(counterpart, credit)
        var withdrawal = debit
        var deposit = counterpart
        withdrawal.linkedTransferId = deposit.id
        deposit.linkedTransferId = withdrawal.id
        withdrawal.excludedFromReports = true
        deposit.excludedFromReports = true
        try await ledger.rows.updatePair(withdrawal, deposit, ifUnchangedFrom: debit, and: counterpart)
        return [withdrawal, deposit, declined]
    }

    private func enterPurchase(_ ledger: Ledger, cash: Account, cancelFirst: Bool) async throws -> Transaction {
        let date = try day(1, 15)
        func draft(_ amount: String) -> ManualEntryDraft {
            var draft = ManualEntryDraft(accountId: nil, currency: .omr, amountText: "", direction: .debit,
                date: date, merchantName: arabic ? "مقهى تجريبي" : "Test café", note: "", categoryId: SampleData.catFoodId)
            draft.selectAccount(cash)
            draft.amountText = amount
            return draft
        }
        if cancelFirst {
            // Cancel dismisses the valid draft without calling insertManual.
            let before = await ledger.rows.checkpointIdentity()
            do {
                let cancelled = try draft("9.750").makeTransaction(accountCurrency: cash.currency).get()
                XCTAssertEqual(cancelled.amount, omr(9_750))
            }
            let after = await ledger.rows.checkpointIdentity()
            XCTAssertEqual(after.epoch, before.epoch)
            let untouched = try await ledger.rows.fetchAll()
            XCTAssertTrue(untouched.isEmpty)
            XCTAssertEqual(BalanceService().balance(for: .account(cash.id), accounts: [cash],
                                                    transactions: untouched).totals, [omr(20_000)])
        }
        let purchase = try draft(amountText).makeTransaction(accountCurrency: cash.currency).get()
        XCTAssertEqual(purchase.amount, omr(3_125))
        XCTAssertEqual(purchase.accountId, cash.id)
        XCTAssertEqual(purchase.direction, .debit)
        try await ledger.rows.insertManual(purchase, expectedAccount: cash)
        return purchase
    }

    private func ingestion(_ ledger: Ledger, defaults: UserDefaults) -> IngestionService {
        let store = FileProtectedAccountMappingStore(
            fileURL: ledger.directory.appendingPathComponent("mappings.json"),
            pendingFileURL: ledger.directory.appendingPathComponent("pending.json"), legacyDefaults: defaults)
        let mapper = AccountMapper(fallbackAccountId: IngestionComposition.unassignedAccountId,
                                   store: store, senderResolver: IngestionComposition.senderResolver)
        let parser = ParsingEngine(templates: IngestionComposition.launchTemplates,
                                   heuristicParser: HeuristicParser(), genericTemplate: GenericBankTemplate())
        return IngestionService(parser: parser, repository: ledger.rows, resolveAccountId: mapper.asResolver,
            ensureAccountExists: { id in
                if id == IngestionComposition.unassignedAccountId {
                    await IngestionComposition.ensureUnassignedAccountExists(in: ledger.accounts)
                }
            })
    }

    private func correctAlert(_ ledger: Ledger, cash: Account, defaults: UserDefaults) async throws -> Transaction {
        let service = ingestion(ledger, defaults: defaults)
        let received = try day(1, 15)
        let outcome = try await service.ingest(rawMessage: alert, source: .manual, review: { _ in received })
        guard case .storedForReview(let pending, let review) = outcome else {
            throw JourneyError.datelessDebitDidNotReachReview
        }
        XCTAssertEqual(review.transactionId, pending.id)
        XCTAssertNil(review.parseResult.date.value)
        XCTAssertEqual(pending.date, received)
        XCTAssertEqual(pending.accountId, IngestionComposition.unassignedAccountId)
        XCTAssertEqual(pending.amount, omr(5_500))
        XCTAssertEqual(pending.direction, .debit)
        XCTAssertEqual(pending.confidence.level, .low)
        let accounts = try await ledger.accounts.fetchAll()
        XCTAssertTrue(accounts.contains { $0.id == pending.accountId })
        let queue = ReviewQueueViewModel(repository: ledger.rows, accounts: accounts,
                                         resolver: MerchantAliasResolver(aliases: []))
        await queue.load()
        XCTAssertFalse(queue.loadFailed)
        XCTAssertEqual(queue.rows.map(\.id), [pending.id])
        let original = try XCTUnwrap(queue.transaction(id: pending.id))
        XCTAssertEqual(original, pending)
        var draft = TransactionEditDraft(transaction: original)
        draft.amountText = amountText
        XCTAssertTrue(original.canReassign(to: cash))
        draft.accountId = cash.id
        let edited = try draft.makeTransaction().get()
        XCTAssertEqual(edited.fieldProvenance?["amount"]?.source, FieldProvenanceEntry.userSource)
        try await ledger.rows.updatePosting(edited, replacing: original, expectedAccount: cash)
        let resolved = await queue.resolveAfterEdit(edited)
        XCTAssertTrue(resolved)
        XCTAssertFalse(queue.loadFailed)
        XCTAssertTrue(queue.rows.isEmpty)
        let retry = try await service.ingest(rawMessage: alert, source: .manual)
        XCTAssertEqual(retry, .duplicate)
        var expected = edited
        expected.confidence = .high
        return expected
    }

    private func verify(_ ledger: Ledger, expected: [Transaction], action: Action, purchase: Transaction,
                        bank: Account, cash: Account, defaults: UserDefaults, access: EntitlementService) async throws {
        let rows = try await ledger.rows.fetchAll()
        XCTAssertEqual(rows.count, expected.count)
        for original in expected {
            let stored = try XCTUnwrap(rows.first { $0.id == original.id })
            // Ordinary Transaction equality ignores provenance, sample status and tag order.
            XCTAssertTrue(TransactionStore.matchesPersistedSnapshot(stored, original),
                          "Persisted transaction changed for \(original.id)")
        }
        let accounts = try await ledger.accounts.fetchAll()
        let saved = try await ledger.rows.fetch(id: purchase.id)
        let row = try XCTUnwrap(saved)
        XCTAssertEqual(row.accountId, cash.id)
        XCTAssertEqual(row.amount, omr(3_125))
        XCTAssertEqual(row.signedAmountMinor, -3_125)
        XCTAssertEqual(row.confidence.level, .high)
        XCTAssertEqual(row.status, .posted)

        if action == .report {
            XCTAssertTrue(access.evaluate(.advancedReports).isAllowed)
            try await verifyReport(ledger, accounts: accounts, purchase: purchase, defaults: defaults)
            return
        }

        let scopes: [(BalanceScope, Int64)] = [
            (.account(bank.id), 80_000), (.account(cash.id), 16_875), (.combinedAll, 96_875)
        ]
        let projection = try await ledger.rows.fetchAnalyticRows(query: TransactionQuery())
        XCTAssertEqual(projection.count, expected.count)
        for (scope, minor) in scopes {
            XCTAssertEqual(BalanceService().balance(for: scope, accounts: accounts, rows: projection).totals, [omr(minor)])
        }
        switch action {
        case .home:
            XCTAssertTrue(access.evaluate(.dashboardCustomization).isAllowed)
            let date = try day(1, 15, hour: 18)
            let home = HomeViewModel(fetchAccounts: { try await ledger.accounts.fetchAll() },
                fetchTransactions: { try await ledger.rows.fetch(query: TransactionQuery()) },
                categories: SampleData.categories, now: { date }, calendar: calendar,
                defaults: defaults, transactionRepository: ledger.rows)
            await home.load()
            XCTAssertTrue(home.hasLoaded)
            XCTAssertFalse(home.loadFailed)
            XCTAssertEqual(home.loadedTransactionCount, 4)
            for (scope, minor) in scopes {
                home.select(scope)
                XCTAssertEqual(home.scope, scope)
                XCTAssertEqual(home.balance.totals, [omr(minor)])
            }
            XCTAssertEqual(home.purchases.map(\.id), [purchase.id])
            XCTAssertEqual(home.todaySpend.totals, [omr(3_125)])
            XCTAssertEqual(home.monthTotals.net, [omr(-3_125)])
        case .review:
            let queue = ReviewQueueViewModel(repository: ledger.rows, accounts: accounts,
                                             resolver: MerchantAliasResolver(aliases: []))
            await queue.load()
            XCTAssertFalse(queue.loadFailed)
            XCTAssertEqual(queue.pendingCount, 0)
            XCTAssertTrue(queue.rows.isEmpty)
            XCTAssertEqual(row.fieldProvenance?["amount"]?.source, FieldProvenanceEntry.userSource)
            XCTAssertEqual(rows.map(\.id), [purchase.id])
        case .entry:
            XCTAssertEqual(rows, [purchase])
            XCTAssertEqual(row.categoryId, SampleData.catFoodId)
        case .report: break
        }
    }

    private func verifyReport(_ ledger: Ledger, accounts: [Account], purchase: Transaction,
                              defaults: UserDefaults) async throws {
        let reports = ReportsViewModel(repository: ledger.rows, categories: SampleData.categories, accounts: accounts)
        reports.configure(accounts: accounts, categories: SampleData.categories, calendar: calendar)
        var scope = LedgerReadScope(generation: 0)
        scope.identity = ledger.rows
        await reports.load(scope: scope)
        XCTAssertFalse(reports.loadFailed)
        XCTAssertEqual(reports.figures?.total, omr(8_125))
        let february = try day(2, 1, hour: 0)
        let bills = RecurringStore(defaults: defaults).items
        XCTAssertEqual(bills.map(\.nextDueDate), [february])
        func committed(at date: Date) throws -> Int64 {
            try XCTUnwrap(CashFlowService().safeToSpend(currency: .omr, balance: omr(96_875),
                transactions: [], recurringItems: bills, now: date, calendar: calendar)).committedMinor
        }
        XCTAssertEqual(try committed(at: day(1, 31)), 0)
        XCTAssertEqual(try committed(at: february), 5_000)
        reports.selectCustomRange(from: february, to: february)
        await reports.waitForReport()
        XCTAssertEqual(reports.figures?.total, omr(5_000))
        XCTAssertEqual(reports.currentSpend.map(\.categoryId), [SampleData.catPhoneId])
        reports.selectCustomRange(from: try day(1, 1), to: try day(1, 31))
        await reports.waitForReport()
        XCTAssertTrue(reports.hasLoaded)
        XCTAssertFalse(reports.loadFailed)
        XCTAssertFalse(reports.result.unresolved)
        XCTAssertFalse(try XCTUnwrap(reports.customRange).contains(february))
        XCTAssertEqual(reports.figures?.total, omr(3_125))
        XCTAssertNil(reports.result.inflowSummary)
        XCTAssertEqual(reports.result.nativeInflow?.amountMinor ?? 0, 0)
        XCTAssertEqual(reports.result.currentFlow, [purchase])
        XCTAssertEqual(reports.accountBreakdown, [AccountSpend(accountId: purchase.accountId, total: omr(3_125), count: 1)])
        let category = try XCTUnwrap(reports.categoryBreakdown.first)
        XCTAssertEqual(reports.categoryBreakdown.count, 1)
        XCTAssertEqual(category.categoryId, SampleData.catFoodId)
        XCTAssertEqual(category.total, omr(3_125))
        XCTAssertEqual(reports.transactions(forCategory: category.categoryId, currency: .omr), [purchase])
        XCTAssertEqual(reports.transactions(forCategory: category.categoryId, currency: .omr,
                                            accountId: purchase.accountId), [purchase])
        XCTAssertTrue(reports.transactions(forCategory: SampleData.catPhoneId, currency: .omr).isEmpty)
    }
}
