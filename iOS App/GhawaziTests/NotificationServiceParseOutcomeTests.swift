// Feature B — background parse-outcome notifications: gating (source / confidence), privacy redaction
// (stealth + hidden-account/locked-category), and no-notify for manual entry / bulk import.
import XCTest
import UserNotifications
@testable import Ghawazi

/// Captures every request `NotificationService` would hand to the OS, without touching the real
/// `UNUserNotificationCenter`. Always reports authorized so scheduling never short-circuits on
/// permission — these tests are about WHICH decisions get built, not the permission flow.
private final class RecordingNotificationCenter: Ghawazi.NotificationCenter, @unchecked Sendable {
    private(set) var addedRequests: [UNNotificationRequest] = []
    private(set) var removedIdentifierBatches: [[String]] = []

    func authorizationStatus() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool { true }
    func add(_ request: UNNotificationRequest) async throws { addedRequests.append(request) }
    func removePending(identifiers: [String]) { removedIdentifierBatches.append(identifiers) }
    func removeAll() {}
}

/// Reproduces an OS notification-center call that does not return promptly. The iOS 27 simulator can
/// enter exactly this state while removing pending requests; cancellation must not pin the main actor
/// while the OS service is unavailable.
private final class BlockingRemovalNotificationCenter: Ghawazi.NotificationCenter, @unchecked Sendable {
    private let stateQueue = DispatchQueue(label: "notification-removal-test-state")
    private var removalStarted = false
    let allowRemovalToFinish = DispatchSemaphore(value: 0)

    func authorizationStatus() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool { true }
    func add(_ request: UNNotificationRequest) async throws {}
    func removePending(identifiers: [String]) {
        stateQueue.sync { removalStarted = true }
        allowRemovalToFinish.wait()
    }
    func removeAll() {}

    func waitUntilRemovalStarts() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if stateQueue.sync(execute: { removalStarted }) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

private actor CompletionFlag {
    private var completed = false
    func markCompleted() { completed = true }
    func isCompleted() -> Bool { completed }
}

/// Models the pending-request set closely enough to prove an overlapping digest replacement cannot
/// leave a stale currency notification behind. The first removal is held open so a second caller can
/// attempt to overtake it deterministically.
private final class ControlledDigestNotificationCenter: Ghawazi.NotificationCenter, @unchecked Sendable {
    private let stateQueue = DispatchQueue(label: "notification-digest-test-state")
    private let allowFirstRemovalToFinish = DispatchSemaphore(value: 0)
    private var removalCalls = 0
    private var pending = Set<String>()
    private var recordedEvents: [String] = []

    func authorizationStatus() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization(options: UNAuthorizationOptions) async -> Bool { true }
    func add(_ request: UNNotificationRequest) async throws {
        stateQueue.sync {
            pending.insert(request.identifier)
            recordedEvents.append("add:\(request.identifier)")
        }
    }
    func removePending(identifiers: [String]) {
        let call = stateQueue.sync { () -> Int in
            removalCalls += 1
            recordedEvents.append("remove-start:\(identifiers.sorted().joined(separator: ","))")
            return removalCalls
        }
        if call == 1 { allowFirstRemovalToFinish.wait() }
        stateQueue.sync {
            pending.subtract(identifiers)
            recordedEvents.append("remove-finish:\(identifiers.sorted().joined(separator: ","))")
        }
    }
    func removeAll() {
        stateQueue.sync { pending.removeAll() }
    }

    func releaseFirstRemoval() { allowFirstRemovalToFinish.signal() }
    func removalCallCount() -> Int { stateQueue.sync { removalCalls } }
    func pendingIdentifiers() -> Set<String> { stateQueue.sync { pending } }
    func events() -> [String] { stateQueue.sync { recordedEvents } }

    func waitForRemovalCallCount(_ expected: Int) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < deadline {
            if removalCallCount() >= expected { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

final class NotificationCancellationConcurrencyTests: XCTestCase {
    func testEmptyCancelReturnsWithoutTouchingNotificationCenter() async {
        let center = RecordingNotificationCenter()
        let service = await MainActor.run {
            NotificationService(center: center, preferences: NotificationPreferences(), isStealth: { false })
        }

        await service.cancel([])

        XCTAssertTrue(center.removedIdentifierBatches.isEmpty)
    }

    func testPendingRemovalDoesNotBlockMainActorWhileWaitingForOS() async {
        let center = BlockingRemovalNotificationCenter()
        let service = await MainActor.run {
            NotificationService(center: center, preferences: NotificationPreferences(), isStealth: { false })
        }
        let completion = CompletionFlag()

        let cancellation = Task { @MainActor in
            await service.cancel(["planned.test"])
            await completion.markCompleted()
        }
        let removalDidStart = await center.waitUntilRemovalStarts()
        XCTAssertTrue(removalDidStart)
        let completedBeforeRelease = await completion.isCompleted()
        XCTAssertFalse(completedBeforeRelease, "cancel must remain awaited while OS removal is blocked")

        let mainActorResponsive = expectation(description: "main actor remains responsive")
        Task { @MainActor in mainActorResponsive.fulfill() }
        // Allow normal SwiftUI launch work to share the actor on a cold simulator. The pre-fix path
        // never yielded at all (and hit XCTest's one-minute execution allowance), so this remains a
        // strict regression gate without making scheduler load look like a failure.
        await fulfillment(of: [mainActorResponsive], timeout: 2.0)

        center.allowRemovalToFinish.signal()
        await cancellation.value
        let completedAfterRelease = await completion.isCompleted()
        XCTAssertTrue(completedAfterRelease)
    }
}

@MainActor
final class NotificationDigestSerializationTests: XCTestCase {
    func testOverlappingDigestReplacementLeavesOnlyTheLatestDigestPending() async {
        let center = ControlledDigestNotificationCenter()
        let preferences = NotificationPreferences()
        preferences.digestCadence = .daily
        let service = NotificationService(center: center, preferences: preferences, isStealth: { false })
        let accountID = UUID()
        let date = Date(timeIntervalSinceReferenceDate: 500)
        let usd = Currency(code: "USD", minorUnitScale: 2)
        let omr = Currency(code: "OMR", minorUnitScale: 3)
        let usdDebit = Transaction(
            accountId: accountID, amount: Money(amountMinor: 1_000, currency: usd),
            direction: .debit, date: date
        )
        let omrDebit = Transaction(
            accountId: accountID, amount: Money(amountMinor: 2_000, currency: omr),
            direction: .debit, date: date
        )

        let first = Task { @MainActor in
            await service.scheduleDigest(debits: [usdDebit], periodToken: "period")
        }
        let firstRemovalStarted = await center.waitForRemovalCallCount(1)
        XCTAssertTrue(firstRemovalStarted)

        let second = Task { @MainActor in
            await service.scheduleDigest(debits: [omrDebit], periodToken: "period")
        }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(
            center.removalCallCount(), 1,
            "a second replacement for the same period must wait for the first transaction to finish"
        )

        center.releaseFirstRemoval()
        await first.value
        await second.value

        XCTAssertEqual(center.pendingIdentifiers(), ["digest.daily.period.OMR"])
        XCTAssertEqual(center.events().last, "add:digest.daily.period.OMR")
    }
}

@MainActor
final class NotificationServiceParseOutcomeTests: XCTestCase {

    /// `NotificationPreferences` persists via `UserDefaults.standard` (no per-instance suite), so every
    /// flag is set EXPLICITLY here — never relying on the ambient default — to keep these tests immune to
    /// state a previous test run may have left behind.
    private func preferences(parsedEnabled: Bool, reviewEnabled: Bool) -> NotificationPreferences {
        let prefs = NotificationPreferences()
        prefs.transactionParsedEnabled = parsedEnabled
        prefs.reviewQueueEnabled = reviewEnabled
        prefs.largeTransactionEnabled = false
        prefs.unusualSpendEnabled = false
        prefs.salaryReceivedEnabled = false
        prefs.plannedPaymentEnabled = false
        prefs.duplicateEnabled = false
        prefs.digestCadence = .off
        prefs.untrackedBalanceEnabled = false
        return prefs
    }

    private func allEnabledPreferences() -> NotificationPreferences {
        preferences(parsedEnabled: true, reviewEnabled: true)
    }

    private func tx(confidence: Confidence, accountId: UUID = UUID(), categoryId: UUID? = nil) -> Transaction {
        Transaction(
            accountId: accountId, amount: Money(amountMinor: 12_500, currency: .omr),
            direction: .debit, date: Date(timeIntervalSince1970: 1_700_000_000),
            merchantName: "Carrefour", categoryId: categoryId, confidence: confidence
        )
    }

    // MARK: - High confidence → the "recorded" notification

    func testHighConfidenceShortcutsSMSSchedulesTransactionParsed() async {
        let center = RecordingNotificationCenter()
        let service = NotificationService(center: center, preferences: allEnabledPreferences(), isStealth: { false })
        await service.evaluateIngested(
            tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil, source: .shortcutsSMS
        )
        XCTAssertTrue(center.addedRequests.contains { $0.content.categoryIdentifier == AlertKind.transactionParsed.rawValue })
    }

    // MARK: - Low confidence → the distinct "needs review" notification

    func testLowConfidenceShortcutsSMSSchedulesParseNeedsReview() async {
        let center = RecordingNotificationCenter()
        let service = NotificationService(center: center, preferences: allEnabledPreferences(), isStealth: { false })
        await service.evaluateIngested(
            tx(confidence: .low), history: [], largeThreshold: nil, expectedSalary: nil, source: .shortcutsSMS
        )
        XCTAssertTrue(center.addedRequests.contains { $0.content.categoryIdentifier == AlertKind.parseNeedsReview.rawValue })
        XCTAssertFalse(center.addedRequests.contains { $0.content.categoryIdentifier == AlertKind.transactionParsed.rawValue },
                       "success and needs-review must be mutually exclusive for one transaction")
    }

    func testHighAndLowNotificationsAreDistinguishable() async {
        let center = RecordingNotificationCenter()
        let prefs = allEnabledPreferences()
        let service = NotificationService(center: center, preferences: prefs, isStealth: { false })
        await service.evaluateIngested(tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil, source: .shortcutsSMS)
        await service.evaluateIngested(tx(confidence: .low), history: [], largeThreshold: nil, expectedSalary: nil, source: .shortcutsSMS)
        let titles = Set(center.addedRequests.map(\.content.title))
        XCTAssertEqual(titles.count, 2, "the two notifications must read differently at a glance")
    }

    // MARK: - Medium confidence → neither (accepted quietly, inspectable in-app)

    func testMediumConfidenceSchedulesNoParseOutcomeNotification() async {
        let center = RecordingNotificationCenter()
        let service = NotificationService(center: center, preferences: allEnabledPreferences(), isStealth: { false })
        await service.evaluateIngested(
            tx(confidence: Confidence(level: .medium, score: 0.6)), history: [], largeThreshold: nil,
            expectedSalary: nil, source: .shortcutsSMS
        )
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    // MARK: - No-notify for manual entry / bulk import

    func testManualEntrySourceNeverSchedulesAParseOutcomeNotification() async {
        let center = RecordingNotificationCenter()
        let service = NotificationService(center: center, preferences: allEnabledPreferences(), isStealth: { false })
        await service.evaluateIngested(
            tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil, source: .manual
        )
        XCTAssertTrue(center.addedRequests.isEmpty, "manual entry must never trigger the automation-payoff notification")
    }

    func testBulkImportSourcesNeverScheduleAParseOutcomeNotification() async {
        for source: ImportSource in [.csv, .statement, .email] {
            let center = RecordingNotificationCenter()
            let service = NotificationService(center: center, preferences: allEnabledPreferences(), isStealth: { false })
            await service.evaluateIngested(
                tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil, source: source
            )
            XCTAssertTrue(center.addedRequests.isEmpty, "\(source) must never trigger a parse-outcome notification storm")
        }
    }

    // MARK: - Opt-in gating

    func testDisabledPreferenceSuppressesTheNotification() async {
        let center = RecordingNotificationCenter()
        let prefs = preferences(parsedEnabled: false, reviewEnabled: false)
        let service = NotificationService(center: center, preferences: prefs, isStealth: { false })
        await service.evaluateIngested(
            tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil, source: .shortcutsSMS
        )
        XCTAssertTrue(center.addedRequests.isEmpty)
    }

    // MARK: - Privacy: hidden account / locked category redaction (independent of global stealth)

    func testHiddenAccountRedactsContentEvenWithoutGlobalStealth() async {
        let center = RecordingNotificationCenter()
        let hiddenAccount = UUID()
        let service = NotificationService(
            center: center, preferences: allEnabledPreferences(), isStealth: { false },
            isSensitiveAccount: { accountId, _ in accountId == hiddenAccount }
        )
        await service.evaluateIngested(
            tx(confidence: .high, accountId: hiddenAccount), history: [], largeThreshold: nil,
            expectedSalary: nil, source: .shortcutsSMS
        )
        let request = try? XCTUnwrap(center.addedRequests.first)
        XCTAssertEqual(request?.content.title, LocalizedTestString.string("notif.masked.title"))
        XCTAssertFalse(request?.content.body.contains("12.500") ?? true)
        XCTAssertFalse(request?.content.body.contains("Carrefour") ?? true)
    }

    func testLockedCategoryRedactsContent() async {
        let center = RecordingNotificationCenter()
        let lockedCategory = UUID()
        let service = NotificationService(
            center: center, preferences: allEnabledPreferences(), isStealth: { false },
            isSensitiveAccount: { _, categoryId in categoryId == lockedCategory }
        )
        await service.evaluateIngested(
            tx(confidence: .high, categoryId: lockedCategory), history: [], largeThreshold: nil,
            expectedSalary: nil, source: .shortcutsSMS
        )
        let request = try? XCTUnwrap(center.addedRequests.first)
        XCTAssertEqual(request?.content.title, LocalizedTestString.string("notif.masked.title"))
    }

    /// Feature B enrichment (`ForwardMessageIntent.evaluateAlerts` now resolves and passes real
    /// `accountName`/`categoryName` strings) must NOT defeat the hidden-account/locked-category masking
    /// gate: `makeContent` discards every decision argument (title/body/args) in favor of neutral masked
    /// copy whenever `isSensitive` is set, regardless of what the caller supplied for display. This is
    /// the regression this task was told to specifically verify.
    func testHiddenAccountRedactsContentEvenWhenAccountNameAndCategoryNameAreSupplied() async {
        let center = RecordingNotificationCenter()
        let hiddenAccount = UUID()
        let categoryId = UUID()
        let service = NotificationService(
            center: center, preferences: allEnabledPreferences(), isStealth: { false },
            isSensitiveAccount: { accountId, _ in accountId == hiddenAccount }
        )
        await service.evaluateIngested(
            tx(confidence: .high, accountId: hiddenAccount, categoryId: categoryId), history: [], largeThreshold: nil,
            expectedSalary: nil, source: .shortcutsSMS,
            accountName: "Bank Muscat", categoryName: "Groceries"
        )
        let request = try? XCTUnwrap(center.addedRequests.first)
        XCTAssertEqual(request?.content.title, LocalizedTestString.string("notif.masked.title"))
        XCTAssertFalse(request?.content.body.contains("Bank Muscat") ?? true)
        XCTAssertFalse(request?.content.body.contains("Groceries") ?? true)
        XCTAssertFalse(request?.content.body.contains("12.500") ?? true)
        XCTAssertFalse(request?.content.body.contains("Carrefour") ?? true)
    }

    func testNonSensitiveAccountShowsRealContent() async {
        let center = RecordingNotificationCenter()
        let service = NotificationService(
            center: center, preferences: allEnabledPreferences(), isStealth: { false },
            isSensitiveAccount: { _, _ in false }
        )
        await service.evaluateIngested(
            tx(confidence: .high), history: [], largeThreshold: nil, expectedSalary: nil,
            source: .shortcutsSMS, accountName: "Bank Muscat"
        )
        let request = try? XCTUnwrap(center.addedRequests.first)
        XCTAssertNotEqual(request?.content.title, LocalizedTestString.string("notif.masked.title"))
    }

    /// Feature B enrichment — `accountName`/`categoryName` must actually reach the rendered body for a
    /// NON-sensitive transaction (the whole point of resolving them in `ForwardMessageIntent.evaluateAlerts`
    /// instead of leaving the generic "Unknown account" / no-category fallback).
    func testNonSensitiveAccountAndCategoryEnrichTheBody() async {
        let center = RecordingNotificationCenter()
        let categoryId = UUID()
        let service = NotificationService(
            center: center, preferences: allEnabledPreferences(), isStealth: { false },
            isSensitiveAccount: { _, _ in false }
        )
        await service.evaluateIngested(
            tx(confidence: .high, categoryId: categoryId), history: [], largeThreshold: nil, expectedSalary: nil,
            source: .shortcutsSMS, accountName: "Bank Muscat", categoryName: "Groceries"
        )
        let request = try? XCTUnwrap(center.addedRequests.first)
        XCTAssertTrue(request?.content.body.contains("Bank Muscat") ?? false)
        XCTAssertTrue(request?.content.body.contains("Groceries") ?? false)
        XCTAssertTrue(request?.content.body.contains("Carrefour") ?? false)
    }
}
