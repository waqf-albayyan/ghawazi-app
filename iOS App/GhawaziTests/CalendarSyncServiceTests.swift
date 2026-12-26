// S19 — orchestration tests for CalendarSyncService with a fake CalendarWriting (no EventKit), plus
// the active-debit source mapping CalendarSyncSettingsRow feeds the service. Deterministic, offline.
import XCTest
@testable import Ghawazi

final class CalendarSyncServiceTests: XCTestCase {

    private let cal = ReportingService.reportCalendar

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 9
        return cal.date(from: c)!
    }

    private func source(_ title: String, _ minor: Int64, _ due: Date, id: UUID = UUID()) -> CalendarSyncSource {
        CalendarSyncSource(id: id, title: title, amount: Money(amountMinor: minor, currency: .omr), dueDate: due)
    }

    /// In-memory writer that records what it upserts and can simulate a permission denial.
    private final class FakeWriter: CalendarWriting, @unchecked Sendable {
        let granted: Bool
        private(set) var upserts: [CalendarEventPlan] = []
        private(set) var requestCount = 0
        init(granted: Bool) { self.granted = granted }
        func requestAccess() async -> Bool { requestCount += 1; return granted }
        func upsert(_ plan: CalendarEventPlan) throws { upserts.append(plan) }
    }

    func testSyncReturnsCountOfFutureSources() async throws {
        let writer = FakeWriter(granted: true)
        let service = CalendarSyncService(writer: writer)
        let now = date(2026, 6, 21)
        let past = source("Old", 5_000, date(2026, 6, 1))
        let future1 = source("Rent", 250_000, date(2026, 7, 1))
        let future2 = source("Phone", 12_000, date(2026, 7, 5))

        let count = try await service.sync(sources: [past, future1, future2], now: now)

        XCTAssertEqual(count, 2, "past-due sources are dropped")
        XCTAssertEqual(writer.upserts.count, 2)
    }

    func testSyncThrowsAccessDeniedWhenWriterDenies() async {
        let writer = FakeWriter(granted: false)
        let service = CalendarSyncService(writer: writer)
        let future = source("Rent", 250_000, date(2026, 7, 1))

        do {
            _ = try await service.sync(sources: [future], now: date(2026, 6, 21))
            XCTFail("expected accessDenied")
        } catch {
            XCTAssertEqual(error as? CalendarSyncError, .accessDenied)
        }
        XCTAssertTrue(writer.upserts.isEmpty, "nothing written when access is denied")
    }

    func testSyncUpsertsMatchPlannerIdentifiers() async throws {
        let writer = FakeWriter(granted: true)
        let service = CalendarSyncService(writer: writer)
        let now = date(2026, 6, 21)
        let s = source("Rent", 250_000, date(2026, 7, 1))

        _ = try await service.sync(sources: [s], now: now)

        let expected = CalendarSyncPlanner.externalIdentifier(for: s)
        XCTAssertEqual(writer.upserts.map(\.externalIdentifier), [expected])
    }

    func testReSyncIsIdempotentByIdentifier() async throws {
        let writer = FakeWriter(granted: true)
        let service = CalendarSyncService(writer: writer)
        let now = date(2026, 6, 21)
        let s = source("Rent", 250_000, date(2026, 7, 1))

        _ = try await service.sync(sources: [s], now: now)
        _ = try await service.sync(sources: [s], now: now)

        let ids = Set(writer.upserts.map(\.externalIdentifier))
        XCTAssertEqual(ids.count, 1, "re-sync targets the same external identifier (no duplicates)")
    }

    // MARK: - Source mapping (CalendarSyncSettingsRow)

    private func item(_ name: String, direction: TransactionDirection, isActive: Bool, due: Date) -> RecurringItem {
        RecurringItem(name: name, amount: Money(amountMinor: 1_000, currency: .omr),
                      frequency: .monthly, direction: direction, nextDueDate: due, isActive: isActive)
    }

    func testOnlyActiveDebitItemsBecomeSources() {
        let due = date(2026, 7, 1)
        let bill = item("Rent", direction: .debit, isActive: true, due: due)
        let salary = item("Salary", direction: .credit, isActive: true, due: due)   // income — excluded
        let inactiveBill = item("Old gym", direction: .debit, isActive: false, due: due)  // excluded

        let sources = CalendarSyncSettingsRow.sources(from: [bill, salary, inactiveBill])

        XCTAssertEqual(sources.count, 1)
        XCTAssertEqual(sources.first?.title, "Rent")
        XCTAssertEqual(sources.first?.id, bill.id)
        XCTAssertEqual(sources.first?.dueDate, due)
    }
}
