// The five JSON lists and the hawl timestamp form one archive domain. Keep the old keys
// and publish a single snapshot only after all changed preferences have been verified.
import Foundation

@MainActor
public final class IslamicFinanceStore: ObservableObject {
    private let defaults: UserDefaults
    @Published private var state: Snapshot

    nonisolated static let metalHoldingsKey = "ghawazi.islamic.metalHoldings"
    nonisolated static let metalPricesKey   = "ghawazi.islamic.metalPrices"
    nonisolated static let sadaqahKey       = "ghawazi.islamic.sadaqah"
    nonisolated static let envelopesKey     = "ghawazi.islamic.envelopes"
    nonisolated static let goldGoalsKey     = "ghawazi.islamic.goldGoals"
    nonisolated static let hawlStartKey     = "ghawazi.islamic.hawlStart"

    private struct Snapshot {
        var hawlSeconds: Double?
        var hawlFailure: DefaultsJSON.Failure?
        var lists: Lists?
    }

    private struct Lists {
        var metalHoldings: DefaultsJSON.Slot<[MetalHolding]>
        var metalPrices: DefaultsJSON.Slot<[MetalPrice]>
        var sadaqah: DefaultsJSON.Slot<[SadaqahEntry]>
        var envelopes: DefaultsJSON.Slot<[SpendingEnvelope]>
        var goldGoals: DefaultsJSON.Slot<[GoldGoal]>

        func requireCurrent() throws {
            try metalHoldings.requireCurrent()
            try metalPrices.requireCurrent()
            try sadaqah.requireCurrent()
            try envelopes.requireCurrent()
            try goldGoals.requireCurrent()
        }
    }

    public var metalHoldings: [MetalHolding] { state.lists?.metalHoldings.value ?? [] }
    public var metalPrices: [MetalPrice] { state.lists?.metalPrices.value ?? [] }
    public var sadaqah: [SadaqahEntry] { state.lists?.sadaqah.value ?? [] }
    public var envelopes: [SpendingEnvelope] { state.lists?.envelopes.value ?? [] }
    public var goldGoals: [GoldGoal] { state.lists?.goldGoals.value ?? [] }
    public var hawlStart: Date? { state.hawlSeconds.map { Date(timeIntervalSince1970: $0) } }
    public var isHydrated: Bool { state.lists != nil }

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(defaults: defaults, deferHeavyLists: false)
    }

    public init(defaults: UserDefaults = .standard, deferHeavyLists: Bool, autoHydrate: Bool = true) {
        self.defaults = defaults
        self.state = Self.read(defaults, deferHeavyLists: deferHeavyLists)
        if deferHeavyLists && autoHydrate {
            Task { await self.hydrate() }
        }
    }

    nonisolated static func decodeHawl(_ stored: Any?) throws -> Double? {
        guard let stored else { return nil }
        guard let number = stored as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { throw DefaultsJSON.Failure.incompatible }
        return number.doubleValue
    }

    nonisolated private static func read(_ defaults: UserDefaults, deferHeavyLists: Bool) -> Snapshot {
        var snapshot = Snapshot()
        do {
            snapshot.hawlSeconds = try decodeHawl(defaults.object(forKey: hawlStartKey))
        } catch {
            snapshot.hawlFailure = DefaultsJSON.report(error, key: hawlStartKey)
        }
        if !deferHeavyLists { snapshot.lists = readLists(defaults) }
        return snapshot
    }

    nonisolated private static func readLists(_ defaults: UserDefaults) -> Lists {
        Lists(
            metalHoldings: DefaultsJSON.Slot(metalHoldingsKey, in: defaults, validate: DefaultsJSON.unique),
            metalPrices: DefaultsJSON.Slot(metalPricesKey, in: defaults, validate: DefaultsJSON.unique),
            sadaqah: DefaultsJSON.Slot(sadaqahKey, in: defaults, validate: DefaultsJSON.unique),
            envelopes: DefaultsJSON.Slot(envelopesKey, in: defaults, validate: DefaultsJSON.unique),
            goldGoals: DefaultsJSON.Slot(goldGoalsKey, in: defaults, validate: DefaultsJSON.unique)
        )
    }

    /// Keep the five independent decodes off the main actor. An early edit materializes
    /// the prior lists first, so it cannot silently replace a list with a singleton.
    public func hydrate() async {
        guard !isHydrated else { return }
        let lists = await Self.decodeAllLists(defaults)
        guard !isHydrated else { return }
        state.lists = lists
    }

    nonisolated private static func decodeAllLists(_ defaults: UserDefaults) async -> Lists {
        async let metalHoldings = DefaultsJSON.Slot<[MetalHolding]>(metalHoldingsKey, in: defaults, validate: DefaultsJSON.unique)
        async let metalPrices = DefaultsJSON.Slot<[MetalPrice]>(metalPricesKey, in: defaults, validate: DefaultsJSON.unique)
        async let sadaqah = DefaultsJSON.Slot<[SadaqahEntry]>(sadaqahKey, in: defaults, validate: DefaultsJSON.unique)
        async let envelopes = DefaultsJSON.Slot<[SpendingEnvelope]>(envelopesKey, in: defaults, validate: DefaultsJSON.unique)
        async let goldGoals = DefaultsJSON.Slot<[GoldGoal]>(goldGoalsKey, in: defaults, validate: DefaultsJSON.unique)
        return await Lists(
            metalHoldings: metalHoldings,
            metalPrices: metalPrices,
            sadaqah: sadaqah,
            envelopes: envelopes,
            goldGoals: goldGoals
        )
    }

    private func materialize() -> Lists {
        if let lists = state.lists { return lists }
        let lists = Self.readLists(defaults)
        state.lists = lists
        return lists
    }

    @discardableResult
    func retryLoad() -> Bool {
        let next = Self.read(defaults, deferHeavyLists: false)
        guard next.hawlFailure == nil, let lists = next.lists else { return false }
        do {
            try lists.requireCurrent()
            try checkHawl(next.hawlSeconds)
            state = next
            return true
        } catch {
            DefaultsJSON.report(error, key: Self.hawlStartKey)
            return false
        }
    }

    private func checkHawl(_ expected: Double?) throws {
        guard try Self.decodeHawl(defaults.object(forKey: Self.hawlStartKey)) == expected else {
            throw DefaultsJSON.Failure.stale
        }
    }

    func requireCurrent() throws {
        if let failure = state.hawlFailure { throw failure }
        try checkHawl(state.hawlSeconds)
        try materialize().requireCurrent()
    }

    @discardableResult
    private func edit<T: Codable>(_ path: WritableKeyPath<Lists, DefaultsJSON.Slot<[T]>>,
                                  _ change: (inout [T]) -> Void) -> Bool {
        var lists = materialize()
        var next = lists[keyPath: path].value ?? []
        change(&next)
        guard lists[keyPath: path].save(next) else { return false }
        state.lists = lists
        return true
    }

    @discardableResult
    public func upsertHolding(_ holding: MetalHolding) -> Bool {
        edit(\.metalHoldings) { upsert(holding, into: &$0) }
    }

    public func removeHolding(_ holding: MetalHolding) {
        edit(\.metalHoldings) { $0.removeAll { $0.id == holding.id } }
    }

    @discardableResult
    public func setPrice(_ price: MetalPrice) -> Bool {
        edit(\.metalPrices) { list in
            list.removeAll { $0.id == price.id }
            list.insert(price, at: 0)
        }
    }

    public func removePrice(_ price: MetalPrice) {
        edit(\.metalPrices) { $0.removeAll { $0.id == price.id } }
    }

    /// The latest known price for a metal in a currency, or `nil` if the user hasn't entered one.
    /// Matches on `metal` + currency *code* (not full `Currency` equality) to stay consistent with the
    /// `MetalPrice.id` dedupe key: a stored price whose `minorUnitScale` drifted across a sync/import
    /// round-trip (e.g. an OMR price decoded at scale 2 instead of 3) must still be found for its pair,
    /// otherwise `setPrice` and `price(for:)` would disagree and a user-entered price would vanish.
    public func price(for metal: PreciousMetal, currency: Currency) -> MetalPrice? {
        metalPrices.first { $0.metal == metal && $0.currency.code == currency.code }
    }

    @discardableResult
    public func addSadaqah(_ entry: SadaqahEntry) -> Bool {
        edit(\.sadaqah) { $0.insert(entry, at: 0) }
    }

    public func removeSadaqah(_ entry: SadaqahEntry) {
        edit(\.sadaqah) { $0.removeAll { $0.id == entry.id } }
    }

    @discardableResult
    public func upsertEnvelope(_ envelope: SpendingEnvelope) -> Bool {
        edit(\.envelopes) { upsert(envelope, into: &$0) }
    }

    public func removeEnvelope(_ envelope: SpendingEnvelope) {
        edit(\.envelopes) { $0.removeAll { $0.id == envelope.id } }
    }

    @discardableResult
    public func upsertGoldGoal(_ goal: GoldGoal) -> Bool {
        edit(\.goldGoals) { upsert(goal, into: &$0) }
    }

    public func removeGoldGoal(_ goal: GoldGoal) {
        edit(\.goldGoals) { $0.removeAll { $0.id == goal.id } }
    }

    @discardableResult
    public func startHawl(at date: Date = Date()) -> Bool {
        saveHawl(date.timeIntervalSince1970)
    }

    @discardableResult
    public func resetHawl() -> Bool {
        saveHawl(nil)
    }

    public func rollHawlForward(now: Date = Date()) {
        guard let start = hawlStart else { return }
        startHawl(at: HawlClock().nextCycleStart(start: start, now: now))
    }

    private func saveHawl(_ seconds: Double?) -> Bool {
        do {
            try writeHawl(seconds, replacing: state.hawlSeconds)
            state.hawlSeconds = seconds
            return true
        } catch {
            DefaultsJSON.report(error, key: Self.hawlStartKey)
            return false
        }
    }

    private func writeHawl(_ seconds: Double?, replacing previous: Double?) throws {
        if let failure = state.hawlFailure { throw failure }
        try checkHawl(previous)
        if let seconds {
            guard seconds.isFinite else { throw DefaultsJSON.Failure.encoding }
            defaults.set(seconds as Any, forKey: Self.hawlStartKey)
        } else {
            defaults.removeObject(forKey: Self.hawlStartKey)
        }
        guard try Self.decodeHawl(defaults.object(forKey: Self.hawlStartKey)) == seconds else {
            throw DefaultsJSON.Failure.writeDenied
        }
    }

    // MARK: - DATA-001 durability adapter

    /// Deterministic, version-1 payload for the complete Islamic-finance domain. The archive
    /// coordinator never reaches into this store's private UserDefaults keys.
    public func exportPayload() throws -> Data {
        try requireCurrent()
        let value = IslamicFinanceDurabilityValue(
            metalHoldings: metalHoldings.sorted { $0.id.uuidString < $1.id.uuidString },
            metalPrices: metalPrices.sorted { $0.id < $1.id },
            sadaqah: sadaqah.sorted { $0.id.uuidString < $1.id.uuidString },
            envelopes: envelopes.sorted { $0.id.uuidString < $1.id.uuidString },
            goldGoals: goldGoals.sorted { $0.id.uuidString < $1.id.uuidString },
            hawlStart: hawlStart
        )
        return try DurabilityPayloadCoder.encode(value, recordCount: value.recordCount)
    }

    public func validateImport(_ payload: Data) throws {
        let decoded: DurabilityPayload<IslamicFinanceDurabilityValue>
        do {
            decoded = try DefaultsJSON.decodePayload(IslamicFinanceDurabilityValue.self, from: payload)
        } catch {
            throw DurabilityArchiveError.invalidPayload(.islamicFinance)
        }
        guard decoded.recordCount == decoded.value.recordCount else {
            throw DurabilityArchiveError.invalidPayload(.islamicFinance)
        }
        try DurabilityPayloadCoder.requireUnique(decoded.value.metalHoldings.map(\.id), domain: .islamicFinance)
        try DurabilityPayloadCoder.requireUnique(decoded.value.metalPrices.map(\.id), domain: .islamicFinance)
        try DurabilityPayloadCoder.requireUnique(decoded.value.sadaqah.map(\.id), domain: .islamicFinance)
        try DurabilityPayloadCoder.requireUnique(decoded.value.envelopes.map(\.id), domain: .islamicFinance)
        try DurabilityPayloadCoder.requireUnique(decoded.value.goldGoals.map(\.id), domain: .islamicFinance)
    }

    public func replaceAll(with payload: Data) throws {
        try validateImport(payload)
        let value = try DefaultsJSON.decodePayload(IslamicFinanceDurabilityValue.self, from: payload).value
        try requireCurrent()
        var lists = materialize()
        var undo: [() throws -> Void] = []
        var key = Self.hawlStartKey
        func replace<T: Codable & Equatable>(_ slot: inout DefaultsJSON.Slot<[T]>, with rows: [T]) throws {
            guard (slot.value ?? []) != rows else { return }
            key = slot.key
            let before = slot.bytes
            try slot.replace(rows, reportFailure: false)
            let after = slot.bytes
            let changedKey = slot.key
            undo.append { [defaults] in
                try DefaultsJSON.write(before, replacing: after, forKey: changedKey, in: defaults)
            }
        }

        do {
            try replace(&lists.metalHoldings, with: value.metalHoldings)
            try replace(&lists.metalPrices, with: value.metalPrices)
            try replace(&lists.sadaqah, with: value.sadaqah)
            try replace(&lists.envelopes, with: value.envelopes)
            try replace(&lists.goldGoals, with: value.goldGoals)
            key = Self.hawlStartKey
            let previous = state.hawlSeconds
            let seconds = value.hawlStart?.timeIntervalSince1970
            if previous != seconds {
                try writeHawl(seconds, replacing: previous)
                undo.append { try self.writeHawl(previous, replacing: seconds) }
            }
            try lists.requireCurrent()
            try checkHawl(seconds)
            state = Snapshot(hawlSeconds: seconds, lists: lists)
        } catch {
            var failure = error as? DefaultsJSON.Failure ?? (error is EncodingError ? .encoding : .damaged)
            for reverse in undo.reversed() {
                do { try reverse() } catch { failure = .rollbackFailed }
            }
            throw DefaultsJSON.report(failure, key: key)
        }
    }

    // MARK: - Helpers

    private func upsert<T: Identifiable>(_ item: T, into list: inout [T]) where T.ID == UUID {
        if let idx = list.firstIndex(where: { $0.id == item.id }) {
            list[idx] = item
        } else {
            list.insert(item, at: 0)
        }
    }

    nonisolated public static func loadList<T: Codable>(_ type: T.Type, key: String,
                                                        defaults: UserDefaults = .standard) -> [T] {
        DefaultsJSON.Slot<[T]>(key, in: defaults).value ?? []
    }
}
