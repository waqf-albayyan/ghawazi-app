// PE-002 / PE-003 / PE-004 — covers the precomputed Goals list view-model that replaces the
// per-kind `filter` + per-currency `totalProgress` scans (and per-row derivations) inside `body`.
import XCTest
@testable import Ghawazi

final class GoalsListDataTests: XCTestCase {

    private func goal(
        name: String,
        kind: GoalKind = .savings,
        currency: Currency = .omr,
        targetMinor: Int64 = 100_000,
        savedMinor: Int64 = 0,
        priority: Int = Goal.defaultPriority,
        archived: Bool = false,
        createdAt: Date = Date(timeIntervalSince1970: 0)
    ) -> Goal {
        let entries = savedMinor == 0 ? [] : [GoalEntry(amountMinor: savedMinor)]
        return Goal(
            name: name, kind: kind, currency: currency, targetMinor: targetMinor,
            entries: entries, priority: priority, isArchived: archived, createdAt: createdAt
        )
    }

    // PE-002 — archived goals are excluded and kinds are grouped into sections once.
    func testSectionsGroupActiveGoalsByKindAndExcludeArchived() {
        let goals = [
            goal(name: "Trip", kind: .savings),
            goal(name: "Car repair", kind: .sinkingFund),
            goal(name: "Old", kind: .savings, archived: true)
        ]
        let data = GoalsListData(goals: goals)

        XCTAssertFalse(data.isEmpty)
        let kinds = data.sections.map(\.kind)
        XCTAssertEqual(kinds, [.savings, .sinkingFund])
        let savingsRows = data.sections.first { $0.kind == .savings }?.rows ?? []
        XCTAssertEqual(savingsRows.count, 1, "archived goal must not appear in a section")
        XCTAssertEqual(savingsRows.first?.name, "Trip")
    }

    // PE-002 — rows are in deterministic prioritized order (priority asc, then createdAt asc).
    func testRowsAreInPrioritizedOrder() {
        let goals = [
            goal(name: "Low priority", kind: .savings, priority: 50,
                 createdAt: Date(timeIntervalSince1970: 100)),
            goal(name: "High priority", kind: .savings, priority: 10,
                 createdAt: Date(timeIntervalSince1970: 200))
        ]
        let data = GoalsListData(goals: goals)
        let names = data.sections.first?.rows.map(\.name) ?? []
        XCTAssertEqual(names, ["High priority", "Low priority"])
    }

    // PE-004 — row data precomputes progress, percent text and the two money values once.
    func testRowDataPrecomputesProgressAndPercentText() {
        let g = goal(name: "Half", targetMinor: 100_000, savedMinor: 50_000)
        let row = GoalRowData(goal: g)
        XCTAssertEqual(row.progress, 0.5, accuracy: 0.0001)
        XCTAssertEqual(row.percentText, "50%")
        XCTAssertEqual(row.saved.amountMinor, 50_000)
        XCTAssertEqual(row.target.amountMinor, 100_000)
        XCTAssertFalse(row.isComplete)
    }

    // PE-004 — identical underlying data produces Equatable row-data so the Equatable row can skip
    // re-evaluation; a changed balance breaks equality.
    func testRowDataEquatableTracksUnderlyingChange() {
        let id = UUID()
        let base = Goal(id: id, name: "G", targetMinor: 100_000,
                        entries: [GoalEntry(amountMinor: 25_000)])
        let same = Goal(id: id, name: "G", targetMinor: 100_000,
                        entries: [GoalEntry(amountMinor: 25_000)])
        let changed = Goal(id: id, name: "G", targetMinor: 100_000,
                           entries: [GoalEntry(amountMinor: 40_000)])
        XCTAssertEqual(GoalRowData(goal: base), GoalRowData(goal: same))
        XCTAssertNotEqual(GoalRowData(goal: base), GoalRowData(goal: changed))
    }

    // PE-003 — one total per present currency, sorted by code, with the combined saved amount.
    func testTotalsAreOnePerCurrencySortedByCode() {
        let goals = [
            goal(name: "A", currency: .omr, targetMinor: 100_000, savedMinor: 40_000),
            goal(name: "B", currency: .omr, targetMinor: 100_000, savedMinor: 10_000),
            goal(name: "C", currency: .usd, targetMinor: 100_000, savedMinor: 30_000)
        ]
        let data = GoalsListData(goals: goals)
        let codes = data.totals.map(\.currency.code)
        XCTAssertEqual(codes, codes.sorted(), "currencies must be in stable sorted order")
        XCTAssertEqual(Set(codes), ["OMR", "USD"])
        let omr = data.totals.first { $0.currency == .omr }
        XCTAssertEqual(omr?.saved.amountMinor, 50_000, "per-currency saved must be the combined total")
    }

    // PE-002 — an all-archived (or empty) goal set yields an empty list-data.
    func testEmptyWhenNoActiveGoals() {
        XCTAssertTrue(GoalsListData(goals: []).isEmpty)
        XCTAssertTrue(GoalsListData(goals: [goal(name: "X", archived: true)]).isEmpty)
    }
}
