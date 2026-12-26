// DATA-001 — closed, versioned inventory for canonical user-authored financial data.
//
// The archive is deliberately independent of transport. BackupService may encrypt it for automatic
// recovery, LocalDataExportService may wrap it for a user-controlled export, and Task 5 may produce a
// scoped account/transaction artifact. All three paths share this manifest and restore coordinator so a
// newly-persisted financial store cannot silently fall out of backup coverage again.
import Foundation
import CryptoKit

public enum DurabilityDomainID: String, Codable, CaseIterable, Sendable {
    case accounts, transactions
    case islamicFinance, nisabSettings, goals, recurringItems
    case liabilities, sharing, recurringEnvelopes, manualAssets
    case budgets, salary
}

public struct DurabilityDomainDescriptor: Equatable, Sendable {
    public let id: DurabilityDomainID
    public let schemaVersion: Int

    public init(id: DurabilityDomainID, schemaVersion: Int) {
        self.id = id
        self.schemaVersion = schemaVersion
    }
}

public protocol DurabilityDomainAdapter: Sendable {
    var descriptor: DurabilityDomainDescriptor { get }
    func exportPayload() async throws -> Data
    func validateImport(_ payload: Data) async throws
    func replaceAll(with payload: Data) async throws
}

public enum DurabilityArchivePurpose: String, Codable, Sendable {
    case recoverySnapshot
    case completePortableArchive
    case scopedTransactionExport
    case scopedScheduleExport
}

public struct DurabilitySection: Codable, Equatable, Sendable {
    public let id: DurabilityDomainID
    public let schemaVersion: Int
    public let payload: Data
    public let recordCount: Int
    public let sha256: String

    public init(
        id: DurabilityDomainID,
        schemaVersion: Int,
        payload: Data,
        recordCount: Int,
        sha256: String? = nil
    ) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.payload = payload
        self.recordCount = recordCount
        self.sha256 = sha256 ?? Self.digest(payload)
    }

    static func digest(_ payload: Data) -> String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }
}

public struct DurabilityArchive: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 2

    public let formatVersion: Int
    public let createdAt: Date
    public let purpose: DurabilityArchivePurpose
    public let sections: [DurabilitySection]

    public init(
        formatVersion: Int = DurabilityArchive.currentFormatVersion,
        createdAt: Date,
        purpose: DurabilityArchivePurpose,
        sections: [DurabilitySection]
    ) {
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.purpose = purpose
        self.sections = sections
    }

    public static func requiredDomains(for purpose: DurabilityArchivePurpose) -> Set<DurabilityDomainID> {
        switch purpose {
        case .recoverySnapshot, .completePortableArchive:
            return Set(DurabilityDomainID.allCases)
        case .scopedScheduleExport:
            return [.accounts, .transactions, .recurringItems]
        case .scopedTransactionExport:
            return [.accounts, .transactions]
        }
    }

    public static func allowedDomains(for purpose: DurabilityArchivePurpose) -> Set<DurabilityDomainID> {
        requiredDomains(for: purpose)
    }
}

public enum DurabilityArchiveError: Error, Equatable, Sendable {
    case missingAdapter(DurabilityDomainID)
    case duplicateAdapter(DurabilityDomainID)
    case missingRequiredSection(DurabilityDomainID)
    case duplicateSection(DurabilityDomainID)
    case purposeIncompatibleSection(DurabilityDomainID, DurabilityArchivePurpose)
    case unknownDomainID(String)
    case unsupportedArchiveVersion(Int)
    case unsupportedSectionVersion(DurabilityDomainID, Int)
    case checksumMismatch(DurabilityDomainID)
    case recordCountMismatch(DurabilityDomainID)
    case invalidPayload(DurabilityDomainID)
    case referentialIntegrity(DurabilityDomainID, String)
    case archiveTooLarge(Int)
    case decodeFailed
    case applyFailed(DurabilityDomainID)
    case rollbackFailed(DurabilityDomainID)
    case restoreInProgress
    case restoreRecoveryRequired
    case restoreJournalUnavailable
    case restoreVerificationFailed
}

public enum DurabilityArchiveCoder {
    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    public static func encode(_ archive: DurabilityArchive) throws -> Data {
        try encoder().encode(archive)
    }

    public static func decode(_ data: Data) throws -> DurabilityArchive {
        guard data.count <= ImportSizeGuard.maxDecodedBytes else {
            throw DurabilityArchiveError.archiveTooLarge(data.count)
        }

        // Decode IDs once as strings before Codable materializes the enum. This preserves an actionable
        // unknown-ID error instead of collapsing it into a generic DecodingError/dataCorrupted result.
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let sections = object["sections"] as? [[String: Any]] {
            for section in sections {
                guard let raw = section["id"] as? String else { continue }
                guard DurabilityDomainID(rawValue: raw) != nil else {
                    throw DurabilityArchiveError.unknownDomainID(raw)
                }
            }
        }

        do {
            return try JSONDecoder().decode(DurabilityArchive.self, from: data)
        } catch let error as DurabilityArchiveError {
            throw error
        } catch {
            throw DurabilityArchiveError.decodeFailed
        }
    }
}

// MARK: - Deterministic payload envelope

struct DurabilityPayload<Value: Codable & Sendable>: Codable, Sendable {
    let recordCount: Int
    let value: Value
}

enum DurabilityPayloadCoder {
    static func encode<Value: Codable & Sendable>(_ value: Value, recordCount: Int) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(DurabilityPayload(recordCount: recordCount, value: value))
    }

    static func decode<Value: Codable & Sendable>(_ type: Value.Type, from data: Data) throws -> DurabilityPayload<Value> {
        try JSONDecoder().decode(DurabilityPayload<Value>.self, from: data)
    }

    static func embeddedRecordCount(in data: Data) throws -> Int {
        struct CountOnly: Decodable { let recordCount: Int }
        return try JSONDecoder().decode(CountOnly.self, from: data).recordCount
    }

    static func requireUnique<ID: Hashable>(_ ids: [ID], domain: DurabilityDomainID) throws {
        guard Set(ids).count == ids.count else { throw DurabilityArchiveError.invalidPayload(domain) }
    }
}

struct IslamicFinanceDurabilityValue: Codable, Sendable {
    let metalHoldings: [MetalHolding]
    let metalPrices: [MetalPrice]
    let sadaqah: [SadaqahEntry]
    let envelopes: [SpendingEnvelope]
    let goldGoals: [GoldGoal]
    let hawlStart: Date?

    var recordCount: Int {
        metalHoldings.count + metalPrices.count + sadaqah.count + envelopes.count + goldGoals.count
            + (hawlStart == nil ? 0 : 1)
    }
}

struct NisabSettingsDurabilityValue: Codable, Sendable {
    let goldMilligrams: Int64
    let silverMilligrams: Int64
}

struct SharingDurabilityValue: Codable, Sendable {
    let splits: [BillSplit]
    let subAccounts: [SubAccount]
    let jointGoals: [JointGoal]
    let households: [Household]
    let householdEntries: [HouseholdLedgerEntry]

    var recordCount: Int {
        splits.count + subAccounts.count + jointGoals.count + households.count + householdEntries.count
    }
}

private struct ClosureDurabilityAdapter: DurabilityDomainAdapter, @unchecked Sendable {
    let descriptor: DurabilityDomainDescriptor
    private let exporter: @Sendable () async throws -> Data
    private let validator: @Sendable (Data) async throws -> Void
    private let replacer: @Sendable (Data) async throws -> Void

    init(
        id: DurabilityDomainID,
        schemaVersion: Int = 1,
        exporter: @escaping @Sendable () async throws -> Data,
        validator: @escaping @Sendable (Data) async throws -> Void,
        replacer: @escaping @Sendable (Data) async throws -> Void
    ) {
        descriptor = DurabilityDomainDescriptor(id: id, schemaVersion: schemaVersion)
        self.exporter = exporter
        self.validator = validator
        self.replacer = replacer
    }

    func exportPayload() async throws -> Data { try await exporter() }
    func validateImport(_ payload: Data) async throws { try await validator(payload) }
    func replaceAll(with payload: Data) async throws { try await replacer(payload) }
}

/// Reads persisted preferences bytes, never UserDefaults' cached or registered domain. Only the
/// ten v2 side-domain keys are decoded; core SwiftData rows require freshly loaded repositories.
/// A custom defaults suite must supply its actual plist URL through the registry's verifier seam.
public enum DurabilityDefaultsDiskVerifier {
    /// Preferences can acknowledge a write before its atomic file replacement is visible.
    /// Retry a well-formed but older snapshot for a bounded interval. Never substitute the
    /// process cache or accept malformed data, a cancelled task or a permanent difference.
    public static func verifyAfterFlush(archive: DurabilityArchive, preferencesURL: URL? = nil) async throws -> Bool {
        try await awaitPublication { try verify(archive: archive, preferencesURL: preferencesURL) }
    }

    static func awaitPublication(_ matches: @Sendable () throws -> Bool) async throws -> Bool {
        // Under sustained writes the simulator took over eight seconds to publish.
        // Check immediately, back off to one-second intervals and retain the journal
        // if the expected bytes still have not appeared after sixteen seconds.
        let delays = [0, 100, 300, 600] + Array(repeating: 1000, count: 15)
        for delay in delays {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            if try matches() { return true }
        }
        return false
    }

    public static func verify(archive: DurabilityArchive, preferencesURL: URL? = nil) throws -> Bool {
        do {
            let location: URL
            if let preferencesURL { location = preferencesURL }
            else {
                guard let identifier = Bundle.main.bundleIdentifier,
                      let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                location = library.appendingPathComponent("Preferences", isDirectory: true)
                    .appendingPathComponent(identifier + ".plist")
            }
            let domain: [String: Any]
            if FileManager.default.fileExists(atPath: location.path) {
                let size = (try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.intValue ?? 0
                guard size > 0, size <= 2 * ImportSizeGuard.maxDecodedBytes else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                let bytes = try Data(contentsOf: location)
                guard let saved = try PropertyListSerialization.propertyList(from: bytes, options: [], format: nil) as? [String: Any] else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                domain = saved
            } else {
                // Absence is evidence only for the stores' actual empty/default representations.
                domain = [:]
            }
            for section in archive.sections where section.id != .accounts && section.id != .transactions {
                let saved = try payload(for: section.id, domain: domain)
                guard DurabilityDomainRegistry.equivalentPayload(section.payload, saved) else { return false }
            }
            return true
        } catch { throw DurabilityArchiveError.restoreVerificationFailed }
    }

    private static func list<Value: Codable & Sendable>(
        _ type: Value.Type, key: String, domain: [String: Any], id: (Value) -> String
    ) throws -> [Value] {
        guard let stored = domain[key] else { return [] }
        guard let bytes = stored as? Data else { throw DurabilityArchiveError.restoreVerificationFailed }
        return try JSONDecoder().decode([Value].self, from: bytes).sorted { id($0) < id($1) }
    }

    private static func arrayPayload<Value: Codable & Sendable>(
        _ type: Value.Type, key: String, domain: [String: Any], id: (Value) -> String
    ) throws -> Data {
        let values = try list(type, key: key, domain: domain, id: id)
        return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
    }

    private static func payload(for id: DurabilityDomainID, domain: [String: Any]) throws -> Data {
        switch id {
        case .accounts, .transactions:
            throw DurabilityArchiveError.restoreVerificationFailed
        case .goals:
            return try arrayPayload(Goal.self, key: GoalStore.storageKey, domain: domain) { $0.id.uuidString }
        case .recurringItems:
            return try arrayPayload(RecurringItem.self, key: RecurringStore.storageKey, domain: domain) { $0.id.uuidString }
        case .liabilities:
            return try arrayPayload(Liability.self, key: LiabilityStore.storageKey, domain: domain) { $0.id.uuidString }
        case .recurringEnvelopes:
            return try arrayPayload(RecurringEnvelope.self, key: RecurringEnvelopeStore.storageKey, domain: domain) { $0.id.uuidString }
        case .manualAssets:
            return try arrayPayload(ManualAsset.self, key: ManualAssetStore.storageKey, domain: domain) { $0.id.uuidString }
        case .budgets:
            return try arrayPayload(Budget.self, key: BudgetStore.storageKey, domain: domain) { $0.id.uuidString }
        case .salary:
            let profile: SalaryProfile?
            if let stored = domain[SalaryStore.storageKey] {
                guard let bytes = stored as? Data else { throw DurabilityArchiveError.restoreVerificationFailed }
                profile = try JSONDecoder().decode(SalaryProfile.self, from: bytes)
            } else { profile = nil }
            return try DurabilityPayloadCoder.encode(profile, recordCount: profile == nil ? 0 : 1)
        case .nisabSettings:
            func weight(_ key: String, fallback: Int64) throws -> Int64 {
                guard let stored = domain[key] else { return fallback }
                guard let number = stored as? NSNumber, number.int64Value > 0 else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                return number.int64Value
            }
            let value = try NisabSettingsDurabilityValue(
                goldMilligrams: weight(NisabSettingsStore.goldKey, fallback: NisabThreshold.goldMilligrams),
                silverMilligrams: weight(NisabSettingsStore.silverKey, fallback: NisabThreshold.silverMilligrams)
            )
            return try DurabilityPayloadCoder.encode(value, recordCount: 1)
        case .islamicFinance:
            let hawlStart: Date?
            if let stored = domain[IslamicFinanceStore.hawlStartKey] {
                guard let number = stored as? NSNumber, number.doubleValue.isFinite else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                hawlStart = Date(timeIntervalSince1970: number.doubleValue)
            } else { hawlStart = nil }
            let value = try IslamicFinanceDurabilityValue(
                metalHoldings: list(MetalHolding.self, key: IslamicFinanceStore.metalHoldingsKey, domain: domain) { $0.id.uuidString },
                metalPrices: list(MetalPrice.self, key: IslamicFinanceStore.metalPricesKey, domain: domain) { $0.id },
                sadaqah: list(SadaqahEntry.self, key: IslamicFinanceStore.sadaqahKey, domain: domain) { $0.id.uuidString },
                envelopes: list(SpendingEnvelope.self, key: IslamicFinanceStore.envelopesKey, domain: domain) { $0.id.uuidString },
                goldGoals: list(GoldGoal.self, key: IslamicFinanceStore.goldGoalsKey, domain: domain) { $0.id.uuidString },
                hawlStart: hawlStart
            )
            return try DurabilityPayloadCoder.encode(value, recordCount: value.recordCount)
        case .sharing:
            let value = try SharingDurabilityValue(
                splits: list(BillSplit.self, key: SharingStore.splitsKey, domain: domain) { $0.id.uuidString },
                subAccounts: list(SubAccount.self, key: SharingStore.subAccountsKey, domain: domain) { $0.id.uuidString },
                jointGoals: list(JointGoal.self, key: SharingStore.jointGoalsKey, domain: domain) { $0.id.uuidString },
                households: list(Household.self, key: SharingStore.householdsKey, domain: domain) { $0.id.uuidString },
                householdEntries: list(HouseholdLedgerEntry.self, key: SharingStore.householdEntriesKey, domain: domain) { $0.id.uuidString }
            )
            return try DurabilityPayloadCoder.encode(value, recordCount: value.recordCount)
        }
    }
}

public struct DurabilityDomainRegistry: Sendable {
    let adapters: [any DurabilityDomainAdapter]
    private let byID: [DurabilityDomainID: any DurabilityDomainAdapter]
    private let restoreCoordinator: DurabilityRestoreCoordinator?
    private let persistedStateVerifier: (@Sendable (DurabilityArchive) async throws -> Bool)?

    public var descriptors: [DurabilityDomainDescriptor] { adapters.map(\.descriptor) }

    public init(
        adapters: [any DurabilityDomainAdapter],
        restoreCoordinator: DurabilityRestoreCoordinator? = nil,
        persistedStateVerifier: (@Sendable (DurabilityArchive) async throws -> Bool)? = nil
    ) throws {
        var byID: [DurabilityDomainID: any DurabilityDomainAdapter] = [:]
        for adapter in adapters {
            let id = adapter.descriptor.id
            guard byID[id] == nil else { throw DurabilityArchiveError.duplicateAdapter(id) }
            byID[id] = adapter
        }
        for id in DurabilityDomainID.allCases where byID[id] == nil {
            throw DurabilityArchiveError.missingAdapter(id)
        }
        self.byID = byID
        self.adapters = DurabilityDomainID.allCases.compactMap { byID[$0] }
        self.restoreCoordinator = restoreCoordinator
        self.persistedStateVerifier = persistedStateVerifier
    }

    @MainActor
    public init(
        transactions: any TransactionRepository,
        accounts: any AccountRepository,
        islamicFinance: IslamicFinanceStore,
        nisabSettings: NisabSettingsStore,
        goals: GoalStore,
        recurringItems: RecurringStore,
        liabilities: LiabilityStore,
        sharing: SharingStore,
        recurringEnvelopes: RecurringEnvelopeStore,
        manualAssets: ManualAssetStore,
        budgets: BudgetStore,
        salary: SalaryStore,
        restoreCoordinator: DurabilityRestoreCoordinator? = nil,
        persistedStateVerifier: @escaping @Sendable (DurabilityArchive) async throws -> Bool = {
            try await DurabilityDefaultsDiskVerifier.verifyAfterFlush(archive: $0)
        }
    ) throws {
        let accountAdapter = ClosureDurabilityAdapter(
            id: .accounts,
            exporter: {
                let values = try await accounts.fetchAll(includeArchived: true)
                    .sorted { $0.id.uuidString < $1.id.uuidString }
                return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
            },
            validator: { payload in
                let decoded = try DurabilityPayloadCoder.decode([Account].self, from: payload)
                guard decoded.recordCount == decoded.value.count else {
                    throw DurabilityArchiveError.invalidPayload(.accounts)
                }
                try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .accounts)
            },
            replacer: { payload in
                let values = try DurabilityPayloadCoder.decode([Account].self, from: payload).value
                try await accounts.deleteAll()
                for account in values { try await accounts.insert(account) }
            }
        )
        let transactionAdapter = ClosureDurabilityAdapter(
            id: .transactions,
            exporter: {
                let values = try await transactions.fetchAll()
                    .sorted { $0.id.uuidString < $1.id.uuidString }
                return try DurabilityPayloadCoder.encode(values, recordCount: values.count)
            },
            validator: { payload in
                let decoded = try DurabilityPayloadCoder.decode([Transaction].self, from: payload)
                guard decoded.recordCount == decoded.value.count else {
                    throw DurabilityArchiveError.invalidPayload(.transactions)
                }
                try DurabilityPayloadCoder.requireUnique(decoded.value.map(\.id), domain: .transactions)
            },
            replacer: { payload in
                let values = try DurabilityPayloadCoder.decode([Transaction].self, from: payload).value
                try await transactions.deleteAll()
                if let store = transactions as? TransactionStore {
                    try await store.insert(values)
                } else {
                    for transaction in values { try await transactions.insert(transaction) }
                }
            }
        )

        try self.init(adapters: [
            accountAdapter,
            transactionAdapter,
            ClosureDurabilityAdapter(
                id: .islamicFinance,
                exporter: { try await islamicFinance.exportPayload() },
                validator: { try await islamicFinance.validateImport($0) },
                replacer: { try await islamicFinance.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .nisabSettings,
                exporter: { try await nisabSettings.exportPayload() },
                validator: { try await nisabSettings.validateImport($0) },
                replacer: { try await nisabSettings.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .goals,
                exporter: { try await goals.exportPayload() },
                validator: { try await goals.validateImport($0) },
                replacer: { try await goals.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .recurringItems,
                exporter: { try await recurringItems.exportPayload() },
                validator: { try await recurringItems.validateImport($0) },
                replacer: { try await recurringItems.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .liabilities,
                exporter: { try await liabilities.exportPayload() },
                validator: { try await liabilities.validateImport($0) },
                replacer: { try await liabilities.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .sharing,
                exporter: { try await sharing.exportPayload() },
                validator: { try await sharing.validateImport($0) },
                replacer: { try await sharing.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .recurringEnvelopes,
                exporter: { try await recurringEnvelopes.exportPayload() },
                validator: { try await recurringEnvelopes.validateImport($0) },
                replacer: { try await recurringEnvelopes.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .manualAssets,
                exporter: { try await manualAssets.exportPayload() },
                validator: { try await manualAssets.validateImport($0) },
                replacer: { try await manualAssets.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .budgets,
                exporter: { try await budgets.exportPayload() },
                validator: { try await budgets.validateImport($0) },
                replacer: { try await budgets.replaceAll(with: $0) }
            ),
            ClosureDurabilityAdapter(
                id: .salary,
                exporter: { try await salary.exportPayload() },
                validator: { try await salary.validateImport($0) },
                replacer: { try await salary.replaceAll(with: $0) }
            ),
        ], restoreCoordinator: restoreCoordinator, persistedStateVerifier: persistedStateVerifier)
    }

    public func makeArchive(
        purpose: DurabilityArchivePurpose,
        createdAt: Date = Date()
    ) async throws -> DurabilityArchive {
        try await capture(purpose: purpose, createdAt: createdAt, beforeQuarantineRepair: false)
    }

    private func capture(purpose: DurabilityArchivePurpose, createdAt: Date,
                         beforeQuarantineRepair: Bool) async throws -> DurabilityArchive {
        let required = DurabilityArchive.requiredDomains(for: purpose)
        var sections: [DurabilitySection] = []
        for adapter in adapters where required.contains(adapter.descriptor.id) {
            try Task.checkCancellation()
            let payload = try await adapter.exportPayload()
            // Treat an adapter's own export as untrusted until its declared decoder accepts it. This
            // catches an unstable or stale Codable representation at archive creation time rather than
            // writing an artifact that only fails later during recovery.
            do {
                try await adapter.validateImport(payload)
            } catch let error as DurabilityArchiveError {
                throw error
            } catch {
                throw DurabilityArchiveError.invalidPayload(adapter.descriptor.id)
            }
            let count: Int
            do {
                count = try DurabilityPayloadCoder.embeddedRecordCount(in: payload)
            } catch {
                throw DurabilityArchiveError.invalidPayload(adapter.descriptor.id)
            }
            sections.append(DurabilitySection(
                id: adapter.descriptor.id,
                schemaVersion: adapter.descriptor.schemaVersion,
                payload: payload,
                recordCount: count
            ))
        }
        let archive = DurabilityArchive(createdAt: createdAt, purpose: purpose, sections: sections)
        if !beforeQuarantineRepair { try await validateRelationships(archive) }
        let byteCount = try DurabilityArchiveCoder.encode(archive).count
        guard byteCount <= ImportSizeGuard.maxDecodedBytes else {
            throw DurabilityArchiveError.archiveTooLarge(byteCount)
        }
        return archive
    }

    @discardableResult
    public func validateArchive(_ data: Data) async throws -> DurabilityArchive {
        try await validate(data, beforeQuarantineRepair: false)
    }

    func validate(_ data: Data, beforeQuarantineRepair: Bool) async throws -> DurabilityArchive {
        let archive = try DurabilityArchiveCoder.decode(data)
        guard archive.formatVersion == DurabilityArchive.currentFormatVersion else {
            throw DurabilityArchiveError.unsupportedArchiveVersion(archive.formatVersion)
        }

        let allowed = DurabilityArchive.allowedDomains(for: archive.purpose)
        let required = DurabilityArchive.requiredDomains(for: archive.purpose)
        var seen = Set<DurabilityDomainID>()
        for section in archive.sections {
            guard seen.insert(section.id).inserted else {
                throw DurabilityArchiveError.duplicateSection(section.id)
            }
            guard allowed.contains(section.id) else {
                throw DurabilityArchiveError.purposeIncompatibleSection(section.id, archive.purpose)
            }
            guard let adapter = byID[section.id] else {
                throw DurabilityArchiveError.missingAdapter(section.id)
            }
            guard section.schemaVersion <= adapter.descriptor.schemaVersion else {
                throw DurabilityArchiveError.unsupportedSectionVersion(section.id, section.schemaVersion)
            }
            guard section.schemaVersion == adapter.descriptor.schemaVersion else {
                throw DurabilityArchiveError.unsupportedSectionVersion(section.id, section.schemaVersion)
            }
            guard DurabilitySection.digest(section.payload) == section.sha256 else {
                throw DurabilityArchiveError.checksumMismatch(section.id)
            }
            let embeddedCount: Int
            do {
                embeddedCount = try DurabilityPayloadCoder.embeddedRecordCount(in: section.payload)
            } catch {
                throw DurabilityArchiveError.invalidPayload(section.id)
            }
            guard embeddedCount == section.recordCount else {
                throw DurabilityArchiveError.recordCountMismatch(section.id)
            }
            do {
                try await adapter.validateImport(section.payload)
            } catch let error as DurabilityArchiveError {
                throw error
            } catch {
                throw DurabilityArchiveError.invalidPayload(section.id)
            }
        }
        for id in DurabilityDomainID.allCases where required.contains(id) && !seen.contains(id) {
            throw DurabilityArchiveError.missingRequiredSection(id)
        }

        if !beforeQuarantineRepair { try await validateRelationships(archive) }
        return archive
    }

    public func restore(_ data: Data) async throws {
        try await restoreReviewed(data, revision: nil, scope: nil)
    }

    func restoreReviewed(_ data: Data, revision: [String]?, scope: DurabilityArchivePurpose?) async throws {
        let archive = try await validateArchive(data)
        if let restoreCoordinator {
            try await restoreCoordinator.restore(archive, using: self, revision: revision, scope: scope)
            return
        }
        let rollback = try await makeArchive(purpose: .recoverySnapshot)
        if let revision, rollback.sections.map(\.sha256) != revision {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        if archive.sections.count != rollback.sections.count {
            let byID = Dictionary(uniqueKeysWithValues: archive.sections.map { ($0.id, $0) })
            let full = DurabilityArchive(createdAt: archive.createdAt, purpose: .recoverySnapshot,
                                         sections: rollback.sections.map { byID[$0.id] ?? $0 })
            try await validateRelationships(full)
        }
        do {
            try await applyValidatedArchive(archive)
        } catch let applyError as DurabilityArchiveError {
            for section in rollback.sections {
                guard let adapter = byID[section.id] else {
                    throw DurabilityArchiveError.rollbackFailed(section.id)
                }
                do {
                    try await adapter.replaceAll(with: section.payload)
                } catch {
                    throw DurabilityArchiveError.rollbackFailed(section.id)
                }
            }
            throw applyError
        }
    }

    /// Call with freshly loaded stores BEFORE UI, ingestion, sync or other writers start. Also call
    /// after a successful journalled restore, using reloaded stores, before permitting further edits.
    /// A failed recovery must keep the application blocked; the journal is retained for retry.
    @discardableResult
    public func recoverInterruptedRestore() async throws -> DurabilityRecoveryOutcome {
        try await restoreCoordinator?.recover(using: self) ?? .none
    }

    func verifiedSource(createdAt: Date = Date(), forRestore: Bool = false) async throws -> DurabilityArchive {
        if try await restoreCoordinator?.hasPendingRecovery() == true {
            throw DurabilityArchiveError.restoreRecoveryRequired
        }
        // Quarantine can leave valid preferences referring to the missing core ledger.
        // Capture that exact before-image only for rollback. Incoming and final data always
        // require full referential integrity, as do exports and automatic backups.
        let repairing = forRestore && restoreCoordinator?.isProduction == true && PersistenceController.needsRecoveryRestore()
        let archive = try await capture(purpose: .recoverySnapshot, createdAt: createdAt,
                                        beforeQuarantineRepair: repairing)
        if let restoreCoordinator {
            if restoreCoordinator.isProduction, !UserDefaults.standard.synchronize() {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
            guard try await matchesPersistedState(archive) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
        }
        return archive
    }

    /// Build a non-destructive portable-import target. No writes occur here. The caller must keep
    /// writers paused between this plan and restore. Recovery snapshots retain replacement semantics.
    /// Unknown historical account ownership, balance anchors and omitted domains are never inferred.
    public func mergePortableArchive(
        _ data: Data, preferIncomingIDs: Set<UUID> = []
    ) async throws -> Data {
        let incoming = try await validateArchive(data)
        guard incoming.purpose != .recoverySnapshot else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        let local = try await makeArchive(purpose: .recoverySnapshot)
        let localByID = Dictionary(uniqueKeysWithValues: local.sections.map { ($0.id, $0) })
        var sections = local.sections
        for remote in incoming.sections {
            guard let current = localByID[remote.id],
                  let index = sections.firstIndex(where: { $0.id == remote.id }) else {
                throw DurabilityArchiveError.missingAdapter(remote.id)
            }
            sections[index] = try Self.mergedSection(
                local: current, incoming: remote, preferIncomingIDs: preferIncomingIDs
            )
        }
        let merged = DurabilityArchive(
            createdAt: incoming.createdAt, purpose: .completePortableArchive, sections: sections
        )
        let encoded = try DurabilityArchiveCoder.encode(merged)
        _ = try await validateArchive(encoded)
        return encoded
    }

    /// Internal apply primitive for the coordinator. It deliberately does not recurse into journalling.
    func applyValidatedArchive(
        _ archive: DurabilityArchive,
        onSectionApplied: (@Sendable (DurabilityDomainID) async -> Void)? = nil
    ) async throws {
        for section in archive.sections {
            guard let adapter = byID[section.id] else { throw DurabilityArchiveError.missingAdapter(section.id) }
            do { try await adapter.replaceAll(with: section.payload) }
            catch { throw DurabilityArchiveError.applyFailed(section.id) }
            await onSectionApplied?(section.id)
        }
    }

    /// Compare canonical exported payloads rather than archive timestamps/purposes. Canonical targets
    /// are re-exported after apply; this is an integrity check, not proof that memory has reached disk.
    func matchesCurrentState(_ expected: DurabilityArchive) async throws -> Bool {
        // Read adapters directly: a half-applied archive may currently contain orphaned references.
        // Calling makeArchive here would reject that partial state before recovery could repair it.
        for section in expected.sections {
            guard let adapter = byID[section.id],
                  section.schemaVersion == adapter.descriptor.schemaVersion else { return false }
            let payload = try await adapter.exportPayload()
            guard try DurabilityPayloadCoder.embeddedRecordCount(in: payload) == section.recordCount,
                  Self.equivalentPayload(section.payload, payload) else { return false }
        }
        return true
    }

    /// Synthetic adapters may prove their own persistence through exportPayload. Production side
    /// stores additionally require a direct preferences-file read before recovery can discard data.
    func matchesPersistedState(_ expected: DurabilityArchive) async throws -> Bool {
        guard let persistedStateVerifier else { return true }
        return try await persistedStateVerifier(expected)
    }

    fileprivate static func equivalentPayload(_ lhs: Data, _ rhs: Data) -> Bool {
        if lhs == rhs { return true }
        guard let a = try? JSONSerialization.jsonObject(with: lhs),
              let b = try? JSONSerialization.jsonObject(with: rhs) else { return false }
        return (a as? NSObject)?.isEqual(b) == true
    }

    static func mergedSection(
        local: DurabilitySection, incoming: DurabilitySection, preferIncomingIDs: Set<UUID>
    ) throws -> DurabilitySection {
        if local.payload == incoming.payload { return local }
        guard let left = try JSONSerialization.jsonObject(with: local.payload) as? [String: Any],
              var right = try JSONSerialization.jsonObject(with: incoming.payload) as? [String: Any] else {
            throw DurabilityArchiveError.invalidPayload(incoming.id)
        }
        // Only top-level arrays of explicit UUID-bearing records admit a reliable generic merge.
        // Compound objects and populated singletons keep the entire local section on conflict.
        if let localRows = left["value"] as? [[String: Any]],
           let remoteRows = right["value"] as? [[String: Any]],
           (localRows + remoteRows).allSatisfy({ row in
               (row["id"] as? String).flatMap(UUID.init(uuidString:)) != nil
           }) {
            var byID: [UUID: [String: Any]] = [:]
            for row in localRows { byID[UUID(uuidString: row["id"] as! String)!] = row }
            for var row in remoteRows {
                let id = UUID(uuidString: row["id"] as! String)!
                if let existing = byID[id] {
                    guard preferIncomingIDs.contains(id) else { continue }
                    // The model has no separate purge flag: nil local source wins conservatively,
                    // including manual rows, even when the user explicitly selects incoming fields.
                    if incoming.id == .transactions,
                       existing["rawMessage"] == nil || existing["rawMessage"] is NSNull {
                        row.removeValue(forKey: "rawMessage")
                    }
                    if incoming.id == .transactions, row["originalAmount"] == nil {
                        row["originalAmount"] = existing["originalAmount"]
                    }
                }
                byID[id] = row
            }
            let rows = byID.keys.sorted { $0.uuidString < $1.uuidString }.compactMap { byID[$0] }
            right["value"] = rows
            right["recordCount"] = rows.count
            let payload = try JSONSerialization.data(withJSONObject: right, options: [.sortedKeys])
            return DurabilitySection(
                id: incoming.id, schemaVersion: incoming.schemaVersion,
                payload: payload, recordCount: rows.count
            )
        }
        // An empty local domain has no authored state to overwrite. Non-empty singleton/compound
        // state is retained wholesale; choosing an incoming singleton needs a separate explicit API.
        return local.recordCount == 0 ? incoming : local
    }

    private func validateRelationships(_ archive: DurabilityArchive) async throws {
        let payloads = Dictionary(uniqueKeysWithValues: archive.sections.map { ($0.id, $0.payload) })
        // A scoped artifact has no side-domain references. Validate retained side records
        // against the complete merged target, never against a filtered subset of rows.

        guard let accountsPayload = payloads[.accounts], let transactionsPayload = payloads[.transactions] else {
            return
        }
        let accounts = try decoded([Account].self, payload: accountsPayload, domain: .accounts)
        let transactions = try decoded([Transaction].self, payload: transactionsPayload, domain: .transactions)
        guard accounts.count <= BackupService.maxImportAccounts,
              transactions.count <= BackupService.maxImportTransactions else { throw BackupError.importTooLarge }
        let accountIDs = Set(accounts.map(\.id))
        let transactionIDs = Set(transactions.map(\.id))

        for transaction in transactions {
            guard accountIDs.contains(transaction.accountId) else {
                throw DurabilityArchiveError.referentialIntegrity(.transactions, transaction.id.uuidString)
            }
            if let linked = transaction.linkedTransferId,
               linked == transaction.id || !transactionIDs.contains(linked) {
                throw DurabilityArchiveError.referentialIntegrity(.transactions, transaction.id.uuidString)
            }
        }

        if let payload = payloads[.islamicFinance] {
            let value = try decoded(IslamicFinanceDurabilityValue.self, payload: payload, domain: .islamicFinance)
            for entry in value.sadaqah {
                if let id = entry.linkedTransactionId, !transactionIDs.contains(id) {
                    throw DurabilityArchiveError.referentialIntegrity(.islamicFinance, entry.id.uuidString)
                }
            }
        }
        if let payload = payloads[.goals] {
            let values = try decoded([Goal].self, payload: payload, domain: .goals)
            for value in values where value.boundAccountID.map({ !accountIDs.contains($0) }) == true {
                throw DurabilityArchiveError.referentialIntegrity(.goals, value.id.uuidString)
            }
        }
        if let payload = payloads[.recurringItems] {
            let values = try decoded([RecurringItem].self, payload: payload, domain: .recurringItems)
            for value in values where value.accountId.map({ !accountIDs.contains($0) }) == true {
                throw DurabilityArchiveError.referentialIntegrity(.recurringItems, value.id.uuidString)
            }
        }
        if let payload = payloads[.liabilities] {
            let values = try decoded([Liability].self, payload: payload, domain: .liabilities)
            for value in values where value.accountId.map({ !accountIDs.contains($0) }) == true {
                throw DurabilityArchiveError.referentialIntegrity(.liabilities, value.id.uuidString)
            }
        }
        if let payload = payloads[.sharing] {
            let value = try decoded(SharingDurabilityValue.self, payload: payload, domain: .sharing)
            for split in value.splits {
                if let id = split.transactionId, !transactionIDs.contains(id) {
                    throw DurabilityArchiveError.referentialIntegrity(.sharing, split.id.uuidString)
                }
            }
        }
    }

    private func decoded<Value: Codable & Sendable>(
        _ type: Value.Type,
        payload: Data,
        domain: DurabilityDomainID
    ) throws -> Value {
        do {
            return try DurabilityPayloadCoder.decode(type, from: payload).value
        } catch let error as DurabilityArchiveError {
            throw error
        } catch {
            throw DurabilityArchiveError.invalidPayload(domain)
        }
    }
}

extension DurabilityArchive {
    static func core(accounts: [Account], transactions: [Transaction], createdAt: Date) throws -> Self {
        guard accounts.count <= BackupService.maxImportAccounts,
              transactions.count <= BackupService.maxImportTransactions else { throw BackupError.importTooLarge }
        return try Self(createdAt: createdAt, purpose: .scopedTransactionExport, sections: [
            DurabilitySection(id: .accounts, schemaVersion: 1,
                              payload: DurabilityPayloadCoder.encode(accounts, recordCount: accounts.count),
                              recordCount: accounts.count),
            DurabilitySection(id: .transactions, schemaVersion: 1,
                              payload: DurabilityPayloadCoder.encode(transactions, recordCount: transactions.count),
                              recordCount: transactions.count)
        ])
    }
}
