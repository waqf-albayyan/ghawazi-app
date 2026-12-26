import Foundation
import SwiftData
import XCTest
@testable import Ghawazi

/// Headless counterparts to the system journeys. OS delivery, presentation and
/// accessibility still need device evidence in each language.
@MainActor
final class SystemJourneys: XCTestCase {
    private struct Sandbox {
        let suite: String
        let directory: URL

        func defaults() throws -> UserDefaults {
            try XCTUnwrap(UserDefaults(suiteName: suite))
        }

        func open() throws -> ModelContainer {
            // Local ledger only. Including the sync outbox would consult the shared
            // recovery generation on delete, outside this test's isolated directory.
            let schema = Schema([AccountDTO.self, TransactionDTO.self])
            let config = ModelConfiguration(url: directory.appendingPathComponent("ledger.store"),
                                            cloudKitDatabase: .none)
            return try ModelContainer(for: schema, configurations: config)
        }
    }

    private func sandbox() throws -> Sandbox {
        let suite = "SystemJourneys.\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try FileManager.default.removeItem(at: directory)
        }
        return Sandbox(suite: suite, directory: directory)
    }

    private let account = Account(name: "Test wallet", type: .cash, currency: .omr)

    private func seed(_ box: Sandbox) async throws -> (target: Transaction, control: Transaction) {
        // TransactionStore keeps its revision sidecar outside the SwiftData container.
        let previous = TransactionStore.mutationStateFileURLOverride
        TransactionStore.mutationStateFileURLOverride = box.directory.appendingPathComponent("identity.json")
        addTeardownBlock { TransactionStore.mutationStateFileURLOverride = previous }
        let container = try box.open()
        let store = TransactionStore(modelContainer: container)
        try await AccountStore(modelContainer: container).insert(account)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let target = Transaction(accountId: account.id, amount: Money(amountMinor: 3_125, currency: .omr),
                                 direction: .debit, date: date, createdAt: date)
        let control = Transaction(accountId: account.id, amount: Money(amountMinor: 20_000, currency: .omr),
                                  direction: .credit, date: date.addingTimeInterval(60), createdAt: date)
        try await store.insertManual(target, expectedAccount: account)
        try await store.insertManual(control, expectedAccount: account)
        return (target, control)
    }

    private func transactionList(_ store: TransactionStore) -> TransactionListViewModel {
        // Inject an empty resolver instead of opening the user's alias store.
        TransactionListViewModel(accounts: [account], fetchTransactions: { try await store.fetchAll() },
                                 fetchOne: { try await store.fetch(id: $0) },
                                 applyDelete: { try await store.delete(id: $0) },
                                 resolver: MerchantAliasResolver(aliases: []))
    }

    private func tap(_ id: UUID) -> NotificationDestination {
        NotificationRouter.destination(categoryIdentifier: AlertKind.transactionParsed.rawValue,
                                       requestIdentifier: "parsed.\(id.uuidString)")
    }

    func testTABS_HiddenTransactionOpensOnceThenResolvesAsMissingAfterDeletion() async throws {
        let box = try sandbox()
        let rows = try await seed(box)
        let layout = DashboardLayoutStore(defaults: try box.defaults())
        layout.setTab(.transactions, enabled: false)
        layout.setTab(.settings, enabled: false)
        let saved = DashboardLayoutStore(defaults: try box.defaults()).layout
        XCTAssertFalse(saved.enabledTabs.contains(.transactions))
        XCTAssertTrue(saved.enabledTabs.contains(.settings))

        let routing = NotificationRoutingCenter()
        routing.pendingDestination = tap(rows.target.id)
        let route = try XCTUnwrap(routing.takePending(isLocked: false, isDecoy: false))
        XCTAssertNil(routing.takePending(isLocked: false, isDecoy: false))
        XCTAssertEqual(saved.tabsForSelection(route.tab), saved.enabledTabs + [.transactions])
        guard case .transactionDetail(let id) = route else { return XCTFail("Expected a detail route") }
        do {
            let store = TransactionStore(modelContainer: try box.open())
            let list = transactionList(store)
            let shown = await list.resolveTransaction(id: id)
            XCTAssertEqual(shown, rows.target)
            let removed = try await list.delete(id: id)
            XCTAssertEqual(removed, rows.target)
        }

        let reopened = TransactionStore(modelContainer: try box.open())
        let remaining = try await reopened.fetchAll()
        XCTAssertEqual(remaining, [rows.control])
        routing.pendingDestination = tap(rows.target.id)
        let replay = try XCTUnwrap(routing.takePending(isLocked: false, isDecoy: false))
        XCTAssertEqual(replay, route)
        guard case .transactionDetail(let missingID) = replay else { return XCTFail("Lost link") }
        let list = transactionList(reopened)
        let missing = await list.resolveTransaction(id: missingID)
        XCTAssertNil(missing, "AsyncTransactionDetail must receive the unavailable state")
        XCTAssertEqual(DashboardLayoutStore(defaults: try box.defaults()).layout.tabsForSelection(.home),
                       saved.enabledTabs)
    }

    func testSETUP_SkipAndCompletedTourDoNotCountAsShortcutReceipt() throws {
        let box = try sandbox()
        let bank = KeychainBankSelectionStore(service: box.suite)
        func reopen() throws -> OnboardingState {
            OnboardingState(bankStore: bank, defaults: try box.defaults())
        }
        let first = try reopen()
        first.recordWizard(.offered)
        first.recordWizard(.skipped)
        // finish() writes @AppStorage on .standard. Use the production completed-tour
        // migration to establish the same persisted flags in the isolated suite.
        let defaults = try box.defaults()
        defaults.set(true, forKey: OnboardingState.legacyHasSeenTourKey)
        let next = try reopen()
        XCTAssertTrue(OnboardingState.persistedHasCompleted(defaults: try box.defaults()))
        XCTAssertTrue(defaults.bool(forKey: OnboardingState.everCompletedKey))
        XCTAssertEqual(next.shortcut, ShortcutProgress(stage: .skipped))
        let checklist = SetupChecklist()
        XCTAssertFalse(checklist.isComplete(.enableAutoInput, state: SetupState(shortcut: next.shortcut)))
        next.recordWizard(.offered)
        XCTAssertEqual(next.shortcut.stage, .skipped)
        next.recordWizard(.instructionsCompleted)
        XCTAssertFalse(OnboardingState.receiveShortcutTest(OnboardingState.testMessage + "x", defaults: defaults))
        XCTAssertEqual(try reopen().shortcut, ShortcutProgress(stage: .instructionsCompleted))

        let receipt = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(OnboardingState.receiveShortcutTest(OnboardingState.testMessage, at: receipt, defaults: defaults))
        let verified = try reopen().shortcut
        XCTAssertEqual(verified.lastTest, receipt)
        XCTAssertNil(verified.lastCapture)
        XCTAssertTrue(checklist.isComplete(.enableAutoInput, state: SetupState(shortcut: verified)))
    }

    func testHELP_BilingualSearchAndPrivateDraftDoNotCarryOverOnReopen() throws {
        XCTAssertNil(CompSupportConfig.whatsAppURL(number: nil))
        XCTAssertNil(CompSupportConfig.whatsAppURL(number: "invalid"))
        let support = try XCTUnwrap(CompSupportConfig.whatsAppURL(number: "+12025550123"))
        XCTAssertEqual(support.scheme, "https")
        XCTAssertEqual(support.host, "wa.me")
        XCTAssertNil(support.query)
        XCTAssertNil(support.fragment)
        let recipient = "support@example.invalid"
        for (language, label, message) in [("en", "A question", "Shortcut + setup?"),
                                            ("ar", "سؤال", "الاختصارات + الإعداد؟")] {
            let locale = Locale(identifier: language)
            XCTAssertEqual(FeedbackKind.question.label.resolved(locale), label)
            let topic = try XCTUnwrap(HelpCatalog.topics.first { $0.id == "automatic-input" })
            let title = topic.title.resolved(locale)
            XCTAssertEqual(HelpCatalog.search(title).map(\.id), [topic.id])
            XCTAssertEqual(title, language == "ar" ? "تسجيل المعاملات تلقائيًا" : "Record transactions automatically")
            let diagnostics = AppDiagnostics(appVersion: "test", build: "1", osVersion: "test",
                                             deviceModel: "fixture", language: language)
            let draft = FeedbackComposer(recipient: recipient).makePayload(
                kind: .question, message: message, diagnostics: diagnostics)
            XCTAssertEqual(draft.body, """
            \(message)

            — — —
            Diagnostics (no financial data)
            App: test (1)
            OS: test
            Device: fixture
            Language: \(language)
            """)
            let url = try XCTUnwrap(draft.mailtoURL)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.scheme, "mailto")
            XCTAssertEqual(components.path, recipient)
            XCTAssertEqual(components.queryItems, [
                URLQueryItem(name: "subject", value: "Ghawazi Question: \(message)"),
                URLQueryItem(name: "body", value: draft.body)
            ])
            // Stop at the preview. No URL opener, share sheet or network client.
            let fresh = FeedbackComposer(recipient: recipient).makePayload(
                kind: .bug, message: "", diagnostics: diagnostics)
            XCTAssertFalse(fresh.body.contains(message))
            XCTAssertFalse(fresh.subject.contains(message))
        }
    }

    private actor Authentication: BiometricAuthenticator {
        private var succeeds = false
        func allowRetry() { succeeds = true }
        nonisolated func canEvaluate() -> Bool { true }
        func authenticate(reason: String) async -> Bool { succeeds }
    }

    private struct NoEnrollment: DomainStateBaselineStore {
        func load() -> Data? { nil }
        func save(_ state: Data?) {}
        func clear() {}
    }

    private struct LockPreference: AppLockEnabledStore {
        let suite: String
        func load() -> Bool? { UserDefaults(suiteName: suite)?.object(forKey: "locked") as? Bool }
        func save(_ enabled: Bool) { UserDefaults(suiteName: suite)?.set(enabled, forKey: "locked") }
    }

    private func lock(_ box: Sandbox, authenticator: Authentication = Authentication()) throws -> AppLockService {
        AppLockService(authenticator: authenticator, defaults: try box.defaults(),
                       baselineStore: NoEnrollment(), enabledStore: LockPreference(suite: box.suite))
    }

    func testLOCK_DeniedUnlockDefersExactNotificationUntilOneSuccessfulUnlock() async throws {
        let box = try sandbox()
        let rows = try await seed(box)
        XCTAssertTrue(try lock(box).enable())
        let routing = NotificationRoutingCenter()
        routing.pendingDestination = tap(rows.target.id)
        let authenticator = Authentication()
        let gate = try lock(box, authenticator: authenticator)
        XCTAssertTrue(gate.isLocked)
        XCTAssertNil(routing.takePending(isLocked: gate.isLocked, isDecoy: false))
        let unlocked = await gate.unlock()
        XCTAssertFalse(unlocked)
        XCTAssertNil(routing.takePending(isLocked: gate.isLocked, isDecoy: false))
        XCTAssertEqual(routing.pendingDestination, .transactionDetail(rows.target.id))

        await authenticator.allowRetry()
        XCTAssertTrue(gate.isLocked)
        let authenticated = await gate.unlock()
        XCTAssertTrue(authenticated)
        let route = try XCTUnwrap(routing.takePending(isLocked: gate.isLocked, isDecoy: false))
        guard case .transactionDetail(let id) = route else { return XCTFail("Expected a detail route") }
        let store = TransactionStore(modelContainer: try box.open())
        let shown = await transactionList(store).resolveTransaction(id: id)
        XCTAssertEqual(shown, rows.target)
        XCTAssertNil(routing.takePending(isLocked: gate.isLocked, isDecoy: false))
        gate.lock()
        XCTAssertTrue(gate.isLocked)
        XCTAssertTrue(try lock(box).isLocked)
        XCTAssertNil(routing.pendingDestination)
    }

    func testDECOY_BackgroundDiscardsEditsAndKeepsRealLedgerBehindUnlock() async throws {
        let box = try sandbox()
        let rows = try await seed(box)
        let gate = try lock(box)
        XCTAssertTrue(gate.enable())
        let pins = DuressPINService(store: InMemoryPINStore(), attempts: InMemoryPINAttemptStore())
        try pins.setRealPIN("482190")
        try pins.setDuressPIN("730462")
        guard pins.attemptUnlock("730462") == .resolved(.duress) else { return XCTFail("Expected decoy") }
        let routing = NotificationRoutingCenter()
        routing.pendingDestination = tap(rows.target.id)
        do {
            let decoy = DecoyScope.make()
            XCTAssertFalse(SettingsHubView.showsMoreHub(isDecoy: true))
            XCTAssertFalse(HomeView.showsLiveStoreTiles(isDecoy: true))
            XCTAssertNil(routing.takePending(isLocked: false, isDecoy: true))
            XCTAssertEqual(BackgroundWidgetRoute.resolve(isLocked: false, isDecoy: true, hidden: false), .mask)
            let accounts = try await decoy.accountRepository.fetchAll()
            XCTAssertFalse(accounts.contains { $0.id == account.id })
            let transactions = try await decoy.transactionRepository.fetchAll()
            XCTAssertTrue(Set(transactions.map(\.id)).isDisjoint(with: [rows.target.id, rows.control.id]))
            let sample = try XCTUnwrap(transactions.first)
            try await decoy.transactionRepository.delete(id: sample.id)
            let deleted = try await decoy.transactionRepository.fetch(id: sample.id)
            XCTAssertNil(deleted)
            let fresh = try await DecoyScope.make().transactionRepository.fetch(id: sample.id)
            XCTAssertEqual(fresh, sample)
        }
        // The decoy only clears the overlay. Dropping its scope leaves the service locked.
        XCTAssertTrue(gate.isLocked)
        XCTAssertNil(routing.takePending(isLocked: gate.isLocked, isDecoy: false))
        guard pins.attemptUnlock("482190") == .resolved(.real) else { return XCTFail("Expected real PIN") }
        gate.didVerifyRealPIN()
        XCTAssertEqual(routing.takePending(isLocked: gate.isLocked, isDecoy: false), .transactionDetail(rows.target.id))
        XCTAssertTrue(SettingsHubView.showsMoreHub(isDecoy: false))
        let reopened = try box.open()
        let accounts = try await AccountStore(modelContainer: reopened).fetchAll(includeArchived: true)
        let remaining = try await TransactionStore(modelContainer: reopened).fetchAll()
        XCTAssertEqual(accounts, [account])
        XCTAssertEqual(remaining, [rows.control, rows.target])
    }

    func testWIDGET_StealthPersistsAndLockBlocksBackgroundFiguresAfterRefresh() throws {
        let box = try sandbox()
        func home() throws -> HomeViewModel {
            HomeViewModel(fetchAccounts: { [] }, fetchTransactions: { [] }, defaults: try box.defaults())
        }
        let gate = try lock(box)
        func route() throws -> BackgroundWidgetRoute {
            BackgroundWidgetRoute.resolve(isLocked: gate.isLocked, isDecoy: false,
                                          hidden: StealthGate.isHidden(defaults: try box.defaults()))
        }
        XCTAssertEqual(try route(), .refresh)
        try home().toggleBalanceHidden()
        XCTAssertTrue(try home().isBalanceHidden)
        XCTAssertEqual(try route(), .mask)
        let amount = Money(amountMinor: 16_875, currency: .omr)
        let masked = StealthGate.redactedMinor(amount, defaults: try box.defaults())
        XCTAssertEqual(masked.amountMinor, 0)
        XCTAssertTrue(gate.enable())
        try home().toggleBalanceHidden()
        XCTAssertFalse(try home().isBalanceHidden)
        XCTAssertEqual(try route(), .mask)
        XCTAssertTrue(try lock(box).isLocked)

        // Both widget providers use this fallback when a protected snapshot is absent.
        let file = box.directory.appendingPathComponent("fallback.json")
        try JSONEncoder().encode(WidgetSnapshot.placeholder).write(to: file, options: .atomic)
        let reopened = try JSONDecoder().decode(WidgetSnapshot.self, from: Data(contentsOf: file))
        for offset in [0.0, 86_400.0] {
            let entry = reopened.dayAdjusted(asOf: reopened.updatedAt.addingTimeInterval(offset))
            XCTAssertTrue(entry.balance.isEmpty)
            XCTAssertTrue(entry.todaySpend.isEmpty)
            XCTAssertEqual(entry.todayCount, 0)
            XCTAssertTrue(entry.scopeLabel.isEmpty)
        }
    }
}
