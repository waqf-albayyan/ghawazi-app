// Household, family and sharing use five legacy preferences but publish one validated snapshot.
import Foundation

@MainActor
public final class SharingStore: ObservableObject {
    @Published private var snapshot = SharingDurabilityValue(
        splits: [], subAccounts: [], jointGoals: [], households: [], householdEntries: []
    )
    @Published private(set) var failure: DefaultsJSON.Failure?
    private(set) var reloadGeneration = UUID()
    private var revision: [String: Data] = [:]
    private let defaults: UserDefaults

    public var splits: [BillSplit] { snapshot.splits }
    public var subAccounts: [SubAccount] { snapshot.subAccounts }
    public var jointGoals: [JointGoal] { snapshot.jointGoals }
    public var households: [Household] { snapshot.households }
    public var householdEntries: [HouseholdLedgerEntry] { snapshot.householdEntries }

    nonisolated static let splitsKey = "ghawazi.sharing.splits"
    nonisolated static let subAccountsKey = "ghawazi.sharing.subAccounts"
    nonisolated static let jointGoalsKey = "ghawazi.sharing.jointGoals"
    nonisolated static let householdsKey = "ghawazi.sharing.households"
    nonisolated static let householdEntriesKey = "ghawazi.sharing.householdEntries"
    private static let keys = [splitsKey, subAccountsKey, jointGoalsKey, householdsKey, householdEntriesKey]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        retryLoad()
    }

    @discardableResult
    func retryLoad() -> Bool {
        var bytes: [String: Data] = [:]
        func list<T: Codable>(_ type: T.Type, _ key: String) throws -> [T] {
            switch DefaultsJSON.read([T].self, forKey: key, in: defaults) {
            case .missing: return []
            case .failed(let error): throw error
            case let .value(items, data):
                try SharingCompatibility.check(data, decoded: items)
                bytes[key] = data
                return items
            }
        }
        do {
            let value = try SharingDurabilityValue(
                splits: list(BillSplit.self, Self.splitsKey),
                subAccounts: list(SubAccount.self, Self.subAccountsKey),
                jointGoals: list(JointGoal.self, Self.jointGoalsKey),
                households: list(Household.self, Self.householdsKey),
                householdEntries: list(HouseholdLedgerEntry.self, Self.householdEntriesKey)
            )
            try Self.validate(value)
            try checkRevision(bytes)
            if bytes != revision { reloadGeneration = UUID() }
            revision = bytes
            snapshot = value
            failure = nil
            return true
        } catch {
            failure = error as? DefaultsJSON.Failure ?? .damaged
            return false
        }
    }

    // MARK: - Bill splits

    @discardableResult
    public func upsertSplit(_ split: BillSplit) -> Bool {
        save(splits: upserting(split, in: splits))
    }

    @discardableResult
    public func removeSplit(_ split: BillSplit) -> Bool {
        save(splits: splits.filter { $0.id != split.id })
    }

    @discardableResult
    public func setParticipantSettled(splitId: UUID, participantId: UUID, settled: Bool) -> Bool {
        var next = splits
        guard let si = next.firstIndex(where: { $0.id == splitId }),
              let pi = next[si].participants.firstIndex(where: { $0.id == participantId }) else {
            return rejectStaleEdit()
        }
        next[si].participants[pi].isSettled = settled
        return save(splits: next)
    }

    /// Settle only the clicked currency line.
    @discardableResult
    public func settleAll(contactKey: String, currency: Currency) -> Bool {
        var next = splits
        for si in next.indices where next[si].currency == currency {
            for pi in next[si].participants.indices where !next[si].participants[pi].isMe {
                if SplitEngine.contactKey(for: next[si].participants[pi]) == contactKey {
                    next[si].participants[pi].isSettled = true
                }
            }
        }
        return save(splits: next)
    }

    // MARK: - Sub-accounts

    @discardableResult
    public func upsertSubAccount(_ sub: SubAccount) -> Bool {
        save(subAccounts: upserting(sub, in: subAccounts))
    }

    @discardableResult
    public func removeSubAccount(_ sub: SubAccount) -> Bool {
        save(subAccounts: subAccounts.filter { $0.id != sub.id })
    }

    @discardableResult
    public func addSubAccountEntry(_ entry: SubAccountEntry, to subId: UUID) -> SubAccount? {
        guard var sub = subAccounts.first(where: { $0.id == subId }) else {
            rejectStaleEdit()
            return nil
        }
        sub.entries.append(entry)
        return upsertSubAccount(sub) ? sub : nil
    }

    @discardableResult
    public func removeSubAccountEntry(_ entryId: UUID, from subId: UUID) -> Bool {
        guard var sub = subAccounts.first(where: { $0.id == subId }) else { return rejectStaleEdit() }
        sub.entries.removeAll { $0.id == entryId }
        return upsertSubAccount(sub)
    }

    @discardableResult
    public func confirmAllowance(subId: UUID, now: Date = Date()) -> Bool {
        guard var sub = subAccounts.first(where: { $0.id == subId }),
              var schedule = sub.allowance, schedule.amountMinor > 0 else { return rejectStaleEdit() }
        sub.entries.append(SubAccountEntry(amountMinor: schedule.amountMinor, date: now, isAllowance: true))
        schedule.lastPaidAt = now
        sub.allowance = schedule
        return upsertSubAccount(sub)
    }

    // MARK: - Joint goals

    @discardableResult
    public func upsertJointGoal(_ goal: JointGoal) -> Bool {
        save(jointGoals: upserting(goal, in: jointGoals))
    }

    @discardableResult
    public func removeJointGoal(_ goal: JointGoal) -> Bool {
        save(jointGoals: jointGoals.filter { $0.id != goal.id })
    }

    @discardableResult
    public func addContribution(_ contribution: JointGoalContribution, to goalId: UUID) -> JointGoal? {
        guard var goal = jointGoals.first(where: { $0.id == goalId }) else {
            rejectStaleEdit()
            return nil
        }
        goal.contributions.append(contribution)
        return upsertJointGoal(goal) ? goal : nil
    }

    @discardableResult
    public func removeContribution(_ contributionId: UUID, from goalId: UUID) -> Bool {
        guard var goal = jointGoals.first(where: { $0.id == goalId }) else { return rejectStaleEdit() }
        goal.contributions.removeAll { $0.id == contributionId }
        return upsertJointGoal(goal)
    }

    // MARK: - Households

    @discardableResult
    public func upsertHousehold(_ household: Household) -> Bool {
        save(households: upserting(household, in: households))
    }

    @discardableResult
    public func removeHousehold(_ household: Household) -> Bool {
        save(households: households.filter { $0.id != household.id },
             householdEntries: householdEntries.filter { $0.householdId != household.id })
    }

    @discardableResult
    public func addHouseholdEntry(_ entry: HouseholdLedgerEntry) -> Bool {
        save(householdEntries: [entry] + householdEntries)
    }

    @discardableResult
    public func removeHouseholdEntry(_ entry: HouseholdLedgerEntry) -> Bool {
        save(householdEntries: householdEntries.filter { $0.id != entry.id })
    }

    public func entries(for householdId: UUID) -> [HouseholdLedgerEntry] {
        householdEntries.filter { $0.householdId == householdId }
    }

    // MARK: - Durability adapter

    public func exportPayload() throws -> Data {
        try requireCurrent()
        let value = SharingDurabilityValue(
            splits: splits.sorted { $0.id.uuidString < $1.id.uuidString },
            subAccounts: subAccounts.sorted { $0.id.uuidString < $1.id.uuidString },
            jointGoals: jointGoals.sorted { $0.id.uuidString < $1.id.uuidString },
            households: households.sorted { $0.id.uuidString < $1.id.uuidString },
            householdEntries: householdEntries.sorted { $0.id.uuidString < $1.id.uuidString }
        )
        return try DurabilityPayloadCoder.encode(value, recordCount: value.recordCount)
    }

    public func validateImport(_ payload: Data) throws {
        _ = try validatedPayload(payload)
    }

    private func validatedPayload(_ payload: Data) throws -> SharingDurabilityValue {
        let decoded: DurabilityPayload<SharingDurabilityValue>
        do {
            decoded = try DurabilityPayloadCoder.decode(SharingDurabilityValue.self, from: payload)
            try SharingCompatibility.check(payload, decoded: decoded)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.sharing)
        }
        let value = decoded.value
        guard decoded.recordCount == value.recordCount else {
            throw DurabilityArchiveError.invalidPayload(.sharing)
        }
        try Self.validate(value)
        return value
    }

    private static func validate(_ value: SharingDurabilityValue) throws {
        try DurabilityPayloadCoder.requireUnique(value.splits.map(\.id), domain: .sharing)
        try DurabilityPayloadCoder.requireUnique(value.subAccounts.map(\.id), domain: .sharing)
        try DurabilityPayloadCoder.requireUnique(value.jointGoals.map(\.id), domain: .sharing)
        try DurabilityPayloadCoder.requireUnique(value.households.map(\.id), domain: .sharing)
        try DurabilityPayloadCoder.requireUnique(value.householdEntries.map(\.id), domain: .sharing)
        for split in value.splits {
            try DurabilityPayloadCoder.requireUnique(split.participants.map(\.id), domain: .sharing)
        }
        for subAccount in value.subAccounts {
            try DurabilityPayloadCoder.requireUnique(subAccount.entries.map(\.id), domain: .sharing)
            guard (subAccount.spendingCapMinor ?? 1) > 0, (subAccount.allowance?.amountMinor ?? 1) > 0 else {
                throw DurabilityArchiveError.invalidPayload(.sharing)
            }
            var balance: Int64 = 0
            for entry in subAccount.entries {
                let (sum, overflow) = balance.addingReportingOverflow(entry.amountMinor)
                guard !overflow, entry.amountMinor != .min else { throw DurabilityArchiveError.invalidPayload(.sharing) }
                balance = sum
            }
        }
        for goal in value.jointGoals {
            try DurabilityPayloadCoder.requireUnique(goal.contributions.map(\.id), domain: .sharing)
            let members = Set(goal.members.map(\.id))
            guard members.count == goal.members.count,
                  goal.contributions.allSatisfy({ members.contains($0.memberId) }) else {
                throw DurabilityArchiveError.referentialIntegrity(.sharing, "goal-member")
            }
        }
        var payers: [UUID: Set<UUID>] = [:]
        for household in value.households {
            let members = Set(household.members.map(\.id))
            guard members.count == household.members.count else { throw DurabilityArchiveError.invalidPayload(.sharing) }
            payers[household.id] = members
        }
        for entry in value.householdEntries where payers[entry.householdId]?.contains(entry.payerId) != true {
            throw DurabilityArchiveError.referentialIntegrity(.sharing, "household-entry")
        }
    }

    public func replaceAll(with payload: Data) throws {
        let value = try validatedPayload(payload)
        // The archive coordinator can immediately reapply its before-image after a denied
        // write. Permit that retry only when the original five keys still match exactly.
        if failure == .writeDenied || failure == .encoding {
            try checkRevision(revision)
            failure = nil
        }
        guard commit(value) else {
            if failure == .rollbackFailed { throw DurabilityArchiveError.rollbackFailed(.sharing) }
            throw DurabilityArchiveError.applyFailed(.sharing)
        }
    }

    // MARK: - Persistence

    @discardableResult
    private func rejectStaleEdit() -> Bool {
        if failure == nil { failure = .stale }
        return false
    }

    private func upserting<T: Identifiable>(_ item: T, in list: [T]) -> [T] {
        var next = list
        if let index = next.firstIndex(where: { $0.id == item.id }) {
            next[index] = item
        } else {
            next.insert(item, at: 0)
        }
        return next
    }

    private func save(splits: [BillSplit]? = nil, subAccounts: [SubAccount]? = nil,
                      jointGoals: [JointGoal]? = nil, households: [Household]? = nil,
                      householdEntries: [HouseholdLedgerEntry]? = nil) -> Bool {
        commit(SharingDurabilityValue(splits: splits ?? self.splits, subAccounts: subAccounts ?? self.subAccounts,
                                      jointGoals: jointGoals ?? self.jointGoals, households: households ?? self.households,
                                      householdEntries: householdEntries ?? self.householdEntries))
    }

    private func checkRevision(_ expected: [String: Data]) throws {
        for key in Self.keys where !DefaultsJSON.matches(expected[key], forKey: key, in: defaults) {
            throw DefaultsJSON.Failure.stale
        }
    }

    private func requireCurrent() throws {
        if let failure { throw failure }
        do {
            try checkRevision(revision)
        } catch {
            failure = .stale
            throw error
        }
    }

    /// Encode everything before the first write, verify each changed key, and publish once.
    /// On failure undo only our own confirmed writes, never a concurrent replacement.
    private func commit(_ value: SharingDurabilityValue) -> Bool {
        var next = revision
        var written: [String] = []
        do {
            try requireCurrent()
            try Self.validate(value)
            let encoder = JSONEncoder()
            if value.splits != splits { next[Self.splitsKey] = try encoder.encode(value.splits) }
            if value.subAccounts != subAccounts { next[Self.subAccountsKey] = try encoder.encode(value.subAccounts) }
            if value.jointGoals != jointGoals { next[Self.jointGoalsKey] = try encoder.encode(value.jointGoals) }
            if value.households != households { next[Self.householdsKey] = try encoder.encode(value.households) }
            if value.householdEntries != householdEntries {
                next[Self.householdEntriesKey] = try encoder.encode(value.householdEntries)
            }
            for key in Self.keys where next[key] != revision[key] {
                try DefaultsJSON.write(next[key], replacing: revision[key], forKey: key, in: defaults)
                written.append(key)
            }
            try checkRevision(next)
            revision = next
            snapshot = value
            return true
        } catch {
            var problem = error as? DefaultsJSON.Failure ?? (error is EncodingError ? .encoding : .damaged)
            for key in written.reversed() {
                do {
                    try DefaultsJSON.write(revision[key], replacing: next[key], forKey: key, in: defaults)
                } catch {
                    problem = .rollbackFailed
                }
            }
            failure = problem
            return false
        }
    }
}
