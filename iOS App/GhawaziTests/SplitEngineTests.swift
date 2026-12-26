// Pure deterministic logic for Category 15 (Household, family & sharing): SplitEngine (#117 bill
// splitting, #118 who-owes-me, #116 household settlement) + SharingEngine (#119 allowance, #120 joint
// goals). Integer minor units only (OMR is 3-decimal); every breakdown must reconcile to the total.
import XCTest
@testable import Ghawazi

final class SplitEngineTests: XCTestCase {

    private let engine = SplitEngine()
    private let sharing = SharingEngine()
    private let cal = ReportingService.reportCalendar

    private func omr(_ minor: Int64) -> Money { Money(amountMinor: minor, currency: .omr) }
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = 12
        return cal.date(from: c)!
    }
    private func person(_ name: String, isMe: Bool = false, exact: Int64? = nil,
                        percent: Int? = nil, shares: Int? = nil, settled: Bool = false,
                        cid: String? = nil) -> SplitParticipant {
        SplitParticipant(name: name, contactIdentifier: cid, isMe: isMe,
                         exactMinor: exact, percent: percent, shares: shares, isSettled: settled)
    }

    // MARK: - #117 Equal split + remainder distribution

    func testEqualSplitDividesEvenly() throws {
        let split = BillSplit(title: "Lunch", totalMinor: 3000, method: .equal,
                              participants: [person("A"), person("B"), person("C")])
        let shares = try engine.shares(for: split)
        XCTAssertEqual(shares.map(\.amountMinor), [1000, 1000, 1000])
    }

    func testEqualSplitDistributesIndivisibleRemainder() throws {
        // 1000 baisa / 3 = 333 each, 1 baisa leftover → must still sum to 1000 exactly.
        let split = BillSplit(title: "Coffee", totalMinor: 1000, method: .equal,
                              participants: [person("A"), person("B"), person("C")])
        let shares = try engine.shares(for: split)
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, 1000,
                       "Shares must reconcile to the exact total — no lost or invented baisa.")
        XCTAssertEqual(shares.map(\.amountMinor).sorted(), [333, 333, 334])
    }

    func testEqualSplitIsDeterministicAcrossRecomputes() throws {
        let p = [person("A"), person("B"), person("C")]
        let split = BillSplit(title: "X", totalMinor: 1000, method: .equal, participants: p)
        let a = try engine.shares(for: split).map(\.amountMinor)
        let b = try engine.shares(for: split).map(\.amountMinor)
        XCTAssertEqual(a, b, "Same input must always give the same breakdown.")
    }

    // MARK: - #117 Exact amounts

    func testExactAmountsMustSumToTotal() {
        let split = BillSplit(title: "Bill", totalMinor: 5000, method: .exactAmounts,
                              participants: [person("A", exact: 2000), person("B", exact: 2000)])
        XCTAssertThrowsError(try engine.shares(for: split)) { error in
            XCTAssertEqual(error as? SplitError, .exactAmountsMismatch(expected: 5000, found: 4000))
        }
    }

    func testExactAmountsValidWhenSumMatches() throws {
        let split = BillSplit(title: "Bill", totalMinor: 5000, method: .exactAmounts,
                              participants: [person("A", exact: 2000), person("B", exact: 3000)])
        XCTAssertEqual(try engine.shares(for: split).map(\.amountMinor), [2000, 3000])
    }

    // MARK: - #117 Percentage

    func testPercentageMustSumTo100() {
        let split = BillSplit(title: "Bill", totalMinor: 1000, method: .percentage,
                              participants: [person("A", percent: 40), person("B", percent: 40)])
        XCTAssertThrowsError(try engine.shares(for: split)) { error in
            XCTAssertEqual(error as? SplitError, .percentagesMustSumTo100(found: 80))
        }
    }

    func testPercentageReconcilesToTotalWithRemainder() throws {
        // 33/33/34 of 1000 → 330/330/340. A trickier total stresses remainder handling.
        let split = BillSplit(title: "Bill", totalMinor: 1000, method: .percentage,
                              participants: [person("A", percent: 33), person("B", percent: 33),
                                             person("C", percent: 34)])
        let shares = try engine.shares(for: split)
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, 1000)
    }

    // MARK: - #117 Shares (weights)

    func testSharesProportional() throws {
        // Weights 1:2:1 of 4000 → 1000/2000/1000.
        let split = BillSplit(title: "Bill", totalMinor: 4000, method: .shares,
                              participants: [person("A", shares: 1), person("B", shares: 2),
                                             person("C", shares: 1)])
        XCTAssertEqual(try engine.shares(for: split).map(\.amountMinor), [1000, 2000, 1000])
    }

    func testSharesRejectsAllZeroWeights() {
        let split = BillSplit(title: "Bill", totalMinor: 1000, method: .shares,
                              participants: [person("A", shares: 0), person("B", shares: 0)])
        XCTAssertThrowsError(try engine.shares(for: split)) { error in
            XCTAssertEqual(error as? SplitError, .sharesMustBePositive)
        }
    }

    func testNoParticipantsThrows() {
        let split = BillSplit(title: "Bill", totalMinor: 1000, method: .equal, participants: [])
        XCTAssertThrowsError(try engine.shares(for: split)) { error in
            XCTAssertEqual(error as? SplitError, .noParticipants)
        }
    }

    // MARK: - #118 Who owes me

    func testAmountsOwedToMeExcludesMeAndSettled() throws {
        let split = BillSplit(title: "Dinner", totalMinor: 3000, method: .equal,
                              participants: [person("Me", isMe: true), person("Ali"),
                                             person("Sara", settled: true)])
        let owed = try engine.amountsOwedToMe(for: split)
        XCTAssertEqual(owed.count, 1)
        XCTAssertEqual(owed.first?.participant.name, "Ali")
        XCTAssertEqual(owed.first?.amountMinor, 1000)
    }

    func testAmountsOwedToMeEmptyWhenNoMePayer() throws {
        let split = BillSplit(title: "Dinner", totalMinor: 3000, method: .equal,
                              participants: [person("Ali"), person("Sara")])
        XCTAssertTrue(try engine.amountsOwedToMe(for: split).isEmpty)
    }

    func testNetBalancesAggregatesSamePersonAcrossBills() {
        let me = person("Me", isMe: true)
        let ali1 = person("Ali", cid: "c1")
        let ali2 = person("Ali", cid: "c1")
        let s1 = BillSplit(title: "Lunch", totalMinor: 2000, method: .equal, participants: [me, ali1])
        let s2 = BillSplit(title: "Taxi", totalMinor: 4000, method: .equal, participants: [me, ali2])
        let balances = engine.netBalances(across: [s1, s2])
        XCTAssertEqual(balances.count, 1, "Same contact must net to a single line.")
        XCTAssertEqual(balances.first?.netMinor, 3000)  // 1000 + 2000
        XCTAssertTrue(balances.first?.owesMe ?? false)
    }

    func testNetBalancesKeepsCurrenciesSeparate() {
        let me = person("Me", isMe: true)
        let ali = person("Ali", cid: "c1")
        let omrSplit = BillSplit(title: "OMR", currency: .omr, totalMinor: 2000,
                                 method: .equal, participants: [me, ali])
        let usd = Currency(code: "USD", minorUnitScale: 2)
        let usdSplit = BillSplit(title: "USD", currency: usd, totalMinor: 1000,
                                 method: .equal, participants: [me, ali])
        let balances = engine.netBalances(across: [omrSplit, usdSplit])
        XCTAssertEqual(balances.count, 2, "No implicit FX — one line per currency.")
    }

    func testTotalOwedToMeSumsPositiveOnly() {
        let me = person("Me", isMe: true)
        let s1 = BillSplit(title: "A", totalMinor: 2000, method: .equal,
                           participants: [me, person("Ali", cid: "c1")])
        let s2 = BillSplit(title: "B", totalMinor: 6000, method: .equal,
                           participants: [me, person("Sara", cid: "c2")])
        XCTAssertEqual(engine.totalOwedToMe(across: [s1, s2], currency: .omr), omr(4000))  // 1000 + 3000
    }

    func testSettledParticipantDropsFromNetting() {
        let me = person("Me", isMe: true)
        let s = BillSplit(title: "A", totalMinor: 2000, method: .equal,
                          participants: [me, person("Ali", settled: true, cid: "c1")])
        XCTAssertTrue(engine.netBalances(across: [s]).isEmpty)
    }

    func testContactKeyDistinguishesContactFromTypedName() {
        let typed = person("Ali")
        let contact = person("Ali", cid: "c1")
        XCTAssertNotEqual(SplitEngine.contactKey(for: typed), SplitEngine.contactKey(for: contact))
        XCTAssertEqual(SplitEngine.contactKey(for: person("ALI")), SplitEngine.contactKey(for: person("ali")),
                       "Typed names net case-insensitively.")
    }

    // MARK: - #116 Household settlement

    func testHouseholdSettlesToZeroSum() {
        let me = person("Me", isMe: true)
        let ali = person("Ali")
        let sara = person("Sara")
        let members = [me, ali, sara]
        let h = UUID()
        let entries = [
            HouseholdLedgerEntry(householdId: h, payerId: me.id, title: "Groceries",
                                 currency: .omr, amountMinor: 9000),
            HouseholdLedgerEntry(householdId: h, payerId: ali.id, title: "Internet",
                                 currency: .omr, amountMinor: 3000)
        ]
        let balances = engine.settle(household: members, entries: entries, currency: .omr)
        // Total 12000 / 3 = 4000 fair share each. Me paid 9000 → +5000; Ali paid 3000 → -1000;
        // Sara paid 0 → -4000. Sum must be exactly zero.
        XCTAssertEqual(balances.reduce(Int64(0)) { $0 + $1.netMinor }, 0,
                       "A settlement must net to zero — no money created or lost.")
        let byName = Dictionary(uniqueKeysWithValues: balances.map { ($0.name, $0.netMinor) })
        XCTAssertEqual(byName["Me"], 5000)
        XCTAssertEqual(byName["Ali"], -1000)
        XCTAssertEqual(byName["Sara"], -4000)
    }

    func testHouseholdEmptyWhenNoEntries() {
        let members = [person("Me", isMe: true), person("Ali")]
        XCTAssertTrue(engine.settle(household: members, entries: [], currency: .omr).isEmpty)
    }

    func testHouseholdSettleNetsToZeroWhenPayerNoLongerMember() {
        // Ali fronted money but was since removed from the household. The settlement must still net to
        // zero — a former payer keeps their claim and is represented in the balances.
        let me = person("Me", isMe: true)
        let ali = person("Ali")        // not included in `members`
        let sara = person("Sara")
        let members = [me, sara]       // Ali removed
        let h = UUID()
        let entries = [
            HouseholdLedgerEntry(householdId: h, payerId: me.id, title: "Groceries",
                                 currency: .omr, amountMinor: 9000),
            HouseholdLedgerEntry(householdId: h, payerId: ali.id, title: "Internet",
                                 currency: .omr, amountMinor: 3000)
        ]
        let balances = engine.settle(household: members, entries: entries, currency: .omr)
        XCTAssertEqual(balances.reduce(Int64(0)) { $0 + $1.netMinor }, 0,
                       "Removing a payer from the member list must not break zero-sum settlement.")
        // 12000 / 3 participants (Me, Sara, Ali) = 4000 each. Me +5000, Ali -1000, Sara -4000.
        let byKey = Dictionary(uniqueKeysWithValues:
            balances.map { ($0.contactKey, $0.netMinor) })
        XCTAssertEqual(byKey[SplitEngine.contactKey(for: me)], 5000)
        // Ali was removed from the members list, so settle() only has his payerId (not his name) and keys
        // his preserved claim by UUID — look it up the same way.
        XCTAssertEqual(byKey[SplitEngine.contactKey(for: SplitParticipant(id: ali.id, name: ""))], -1000)
        XCTAssertEqual(byKey[SplitEngine.contactKey(for: sara)], -4000)
    }

    func testDistributeDoesNotTrapOnLargeWeights() {
        // A pathological total × weight that would overflow Int64 must clamp, not trap. The shares still
        // reconcile to the total (the leftover loop fixes up the floor sum).
        let big: Int64 = 9_000_000_000_000_000_000   // near Int64.max
        let split = BillSplit(title: "Huge", totalMinor: big, method: .shares,
                              participants: [person("A", shares: 1_000_000_000),
                                             person("B", shares: 1_000_000_000)])
        let shares = try? engine.shares(for: split)
        XCTAssertNotNil(shares, "Engine must not trap on overflow-magnitude inputs.")
        XCTAssertEqual(shares?.reduce(Int64(0)) { $0 + $1.amountMinor }, big,
                       "Shares must still reconcile to the total under overflow clamping.")
    }

    func testNetBalancesPreservesContactKeyContainingPipe() {
        // A typed name containing '|' must not corrupt the contactKey (which previously was re-derived by
        // splitting on '|'). settleAll keys off contactKey, so a broken key would make settle a no-op.
        let me = person("Me", isMe: true)
        let weird = person("a|b")
        let split = BillSplit(title: "Dinner", currency: .omr, totalMinor: 2000, method: .equal,
                              participants: [me, weird])
        let balances = engine.netBalances(across: [split])
        XCTAssertEqual(balances.count, 1)
        XCTAssertEqual(balances.first?.contactKey, SplitEngine.contactKey(for: weird),
                       "contactKey must be stored verbatim, not reconstructed from the map key.")
        XCTAssertEqual(balances.first?.netMinor, 1000)
    }

    // MARK: - #119 Allowance scheduling

    func testAllowanceDueImmediatelyWhenNeverPaid() {
        let sub = SubAccount(name: "Sara", currency: .omr,
                             allowance: AllowanceSchedule(amountMinor: 5000, cadence: .weekly, lastPaidAt: nil))
        XCTAssertEqual(sharing.dueAllowance(for: sub, now: date(2026, 1, 1)), omr(5000))
    }

    func testAllowanceNotDueWithinSamePeriod() {
        let paid = date(2026, 1, 1)
        let sub = SubAccount(name: "Sara", currency: .omr,
                             allowance: AllowanceSchedule(amountMinor: 5000, cadence: .monthly, lastPaidAt: paid))
        XCTAssertNil(sharing.dueAllowance(for: sub, now: date(2026, 1, 15)))
    }

    func testAllowanceDueAfterCadenceElapses() {
        let paid = date(2026, 1, 1)
        let sub = SubAccount(name: "Sara", currency: .omr,
                             allowance: AllowanceSchedule(amountMinor: 5000, cadence: .monthly, lastPaidAt: paid))
        XCTAssertEqual(sharing.dueAllowance(for: sub, now: date(2026, 2, 1)), omr(5000))
    }

    func testAllowanceNoneWhenNoSchedule() {
        let sub = SubAccount(name: "Omar", currency: .omr)
        XCTAssertNil(sharing.dueAllowance(for: sub))
    }

    func testSubAccountBalanceDerivedFromEntries() {
        let sub = SubAccount(name: "Omar", currency: .omr, entries: [
            SubAccountEntry(amountMinor: 10000),
            SubAccountEntry(amountMinor: -3500)
        ])
        XCTAssertEqual(sub.balanceMinor, 6500)
    }

    func testIsOverCapOnlyWhenNetSpendBeyondCap() {
        var sub = SubAccount(name: "Omar", currency: .omr,
                             entries: [SubAccountEntry(amountMinor: -500)], spendingCapMinor: 1000)
        XCTAssertFalse(sharing.isOverCap(sub), "Within cap is not over.")
        sub = SubAccount(name: "Omar", currency: .omr,
                         entries: [SubAccountEntry(amountMinor: -1500)], spendingCapMinor: 1000)
        XCTAssertTrue(sharing.isOverCap(sub))
    }

    func testIsOverCapFlaggedExactlyAtCap() {
        // "At/over the cap" semantics: spending exactly to the cap (balance == -cap) is flagged.
        let sub = SubAccount(name: "Omar", currency: .omr,
                             entries: [SubAccountEntry(amountMinor: -1000)], spendingCapMinor: 1000)
        XCTAssertTrue(sharing.isOverCap(sub), "Spending exactly at the cap must be flagged (at/over).")
    }

    // MARK: - #120 Joint goals

    func testMemberTotalsIncludeZeroContributors() {
        let ali = person("Ali"); let sara = person("Sara")
        let goal = JointGoal(name: "Trip", currency: .omr, targetMinor: 100000,
                             members: [ali, sara],
                             contributions: [JointGoalContribution(memberId: ali.id, amountMinor: 30000)])
        let totals = sharing.memberTotals(for: goal)
        XCTAssertEqual(totals.count, 2)
        XCTAssertEqual(totals.first?.member.id, ali.id)         // largest first
        XCTAssertEqual(totals.first?.contributed, omr(30000))
        XCTAssertEqual(totals.last?.contributed, omr(0))         // Sara hasn't chipped in
    }

    func testJointGoalProgressAndRemaining() {
        let ali = person("Ali")
        let goal = JointGoal(name: "Gift", currency: .omr, targetMinor: 10000, members: [ali],
                             contributions: [JointGoalContribution(memberId: ali.id, amountMinor: 4000)])
        XCTAssertEqual(goal.savedMinor, 4000)
        XCTAssertEqual(goal.remainingMinor, 6000)
        XCTAssertEqual(goal.progress, 0.4, accuracy: 0.0001)
        XCTAssertFalse(goal.isComplete)
    }

    func testSuggestedRemainingSharesSumToRemaining() {
        let m = [person("A"), person("B"), person("C")]
        let goal = JointGoal(name: "Trip", currency: .omr, targetMinor: 10000, members: m,
                             contributions: [JointGoalContribution(memberId: m[0].id, amountMinor: 1000)])
        // remaining = 9000; split across 3 = 3000 each, sums back to 9000.
        let shares = sharing.suggestedRemainingShares(for: goal)
        XCTAssertEqual(shares.reduce(Int64(0)) { $0 + $1.amountMinor }, goal.remainingMinor)
    }

    func testSuggestedRemainingSharesEmptyWhenComplete() {
        let ali = person("Ali")
        let goal = JointGoal(name: "Done", currency: .omr, targetMinor: 5000, members: [ali],
                             contributions: [JointGoalContribution(memberId: ali.id, amountMinor: 5000)])
        XCTAssertTrue(sharing.suggestedRemainingShares(for: goal).isEmpty)
    }

    // MARK: - Codable backward-compatibility (additive-optional)

    func testBillSplitDecodesWithMissingOptionalFields() throws {
        // A minimal payload (pre-new-fields) must still decode with defaults.
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old","totalMinor":1000,
         "date":0,"createdAt":0}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        let split = try decoder.decode(BillSplit.self, from: json)
        XCTAssertEqual(split.method, .equal)
        XCTAssertEqual(split.currency, .omr)
        XCTAssertTrue(split.participants.isEmpty)
    }
}
