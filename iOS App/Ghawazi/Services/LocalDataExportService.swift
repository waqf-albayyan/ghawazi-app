// On-device ownership export and minimized sharing. Production writes a protected v2 archive.
// Only complete exports include retained source messages and the diagnostic privacy sidecar.
// The legacy injected provider path keeps its original CSV framing for compatibility.
import Foundation

/// Builds the complete on-device data export artifact.
public final class LocalDataExportService: @unchecked Sendable {

    /// Marker line identifying a full local export (distinct from the auto-backup CSV marker).
    public static let marker = "GHAWAZI-FULL-EXPORT v1"
    public static let durabilityMarker = "GHAWAZI-FULL-EXPORT v2"

    /// Fabricated-data honesty flag (portfolio review, 2026-07-22): human-readable disclosure line
    /// prepended to the export whenever ANY included transaction carries `isSampleData` — e.g. the demo
    /// cohort or the in-memory demo-mode scope, should either ever be wired to the live repositories this
    /// service reads from. A recipient of the file (the user, a family member, an accountant) must never
    /// be able to mistake fabricated rows for real money just because a single manifest note was easy to
    /// miss — so this line sits at the very top, and every flagged row ALSO carries its own
    /// `isSampleData=true` column (see `CSVBackupBundle.transactionColumns`), matching the disclosure
    /// even if this header line is stripped or the file is re-split into its per-section CSVs.
    public static let sampleDataNotice =
        "# SAMPLE DATA WARNING: this export contains fabricated demo transactions (isSampleData=true rows). " +
        "Do not treat any flagged row as real money."

    static let privacyLedgerSection = "privacy-ledger.csv"

    private let accountsProvider: @Sendable () async throws -> [Account]
    private let transactionsProvider: @Sendable () async throws -> [Transaction]
    private let egressProvider: @Sendable () -> [DataEgressEvent]
    private let durabilityRegistry: DurabilityDomainRegistry?

    public init(
        accounts: @escaping @Sendable () async throws -> [Account],
        transactions: @escaping @Sendable () async throws -> [Transaction],
        egressEvents: @escaping @Sendable () -> [DataEgressEvent] = { [] }
    ) {
        self.accountsProvider = accounts
        self.transactionsProvider = transactions
        self.egressProvider = egressEvents
        self.durabilityRegistry = nil
    }

    /// Convenience init wiring the live repositories + egress ledger.
    public init(
        transactionRepository: any TransactionRepository,
        accountRepository: any AccountRepository,
        egressLedger: DataEgressLedger,
        durabilityRegistry: DurabilityDomainRegistry
    ) {
        self.accountsProvider = { try await accountRepository.fetchAll(includeArchived: true) }
        self.transactionsProvider = { try await transactionRepository.fetchAll() }
        self.egressProvider = { egressLedger.events() }
        self.durabilityRegistry = durabilityRegistry
    }

    /// Full export before encryption, including the privacy ledger outside the finance manifest.
    public func exportData(now: Date = Date()) async throws -> Data {
        if let durabilityRegistry {
            let source = try await durabilityRegistry.verifiedSource(createdAt: now)
            let archive = DurabilityArchive(createdAt: now, purpose: .completePortableArchive, sections: source.sections)
            let envelope = LocalDataDurabilityEnvelope(
                marker: Self.durabilityMarker,
                archive: archive,
                containsSampleData: try containsSampleData(in: archive),
                privacyLedger: egressProvider().sorted {
                    ($0.date, $0.id.uuidString) < ($1.date, $1.id.uuidString)
                }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(envelope)
            guard data.count <= ImportSizeGuard.maxDecodedBytes else {
                throw DurabilityArchiveError.archiveTooLarge(data.count)
            }
            guard let inner = Self.durabilityArchiveData(from: data),
                  try await durabilityRegistry.validateArchive(inner) == archive else { throw BackupError.decodeFailed }
            return data
        }

        // Compatibility-only injected-closure path retained for older focused tests and callers. The
        // production composition root always supplies the registry and therefore writes v2 above.
        let accounts = try await accountsProvider()
        let transactions = try await transactionsProvider()
        let snapshot = BackupSnapshot(accounts: accounts, transactions: transactions, createdAt: now)

        // Reuse the device-local CSV bundle (carries rawMessage for completeness), then re-frame it
        // under the full-export marker and append the privacy ledger.
        let csvBundle = String(decoding: CSVBackupBundle.encode(snapshot), as: UTF8.self)
        // SEC-13: re-frame by swapping ONLY the leading marker line, not every occurrence. A blind
        // `replacingOccurrences` would rewrite the marker string if it also appears inside a note or
        // rawMessage data row, silently corrupting the export. `CSVBackupBundle.encode` always emits
        // `marker + "\n"` as the first line, so strip exactly that prefix and prepend our marker once.
        let markerPrefix = CSVBackupBundle.marker + "\n"
        var body = csvBundle.hasPrefix(markerPrefix)
            ? Self.marker + "\n" + String(csvBundle.dropFirst(markerPrefix.count))
            : csvBundle

        // SEC-14: guarantee the CSV body ends with exactly one newline so the ledger header always
        // starts on its own `### ` line; otherwise `splitSections` would not recognize the ledger
        // section and it would be silently dropped from the "complete" export.
        if !body.hasSuffix("\n") { body += "\n" }

        // Fabricated-data honesty flag: disclose right under the marker line (before any data section)
        // when this export carries even one sample/demo transaction, so the warning is the first thing a
        // reader sees — not buried after hundreds of real rows.
        if transactions.contains(where: { $0.isSampleData }) {
            let markerPrefix = Self.marker + "\n"
            if body.hasPrefix(markerPrefix) {
                body = markerPrefix + Self.sampleDataNotice + "\n" + String(body.dropFirst(markerPrefix.count))
            }
        }

        var out = body
        out += "### " + Self.privacyLedgerSection + "\n"
        out += privacyLedgerCSV(egressProvider())
        let data = Data(out.utf8)
        guard data.count <= ImportSizeGuard.maxDecodedBytes else { throw BackupError.importTooLarge }
        let decoded = try CSVBackupBundle.decode(data)
        guard decoded.accounts.count == accounts.count, decoded.transactions.count == transactions.count else {
            throw BackupError.decodeFailed
        }
        return data
    }

    private func containsSampleData(in archive: DurabilityArchive) throws -> Bool {
        guard let section = archive.sections.first(where: { $0.id == .transactions }) else { return false }
        return try DurabilityPayloadCoder.decode([Transaction].self, from: section.payload)
            .value.contains(where: \.isSampleData)
    }

    /// Returns the canonical v2 archive inside a full-local-export sidecar, or nil for another format.
    static func durabilityArchiveData(from data: Data) -> Data? {
        guard let envelope = try? JSONDecoder().decode(LocalDataDurabilityEnvelope.self, from: data),
              envelope.marker == durabilityMarker else { return nil }
        return try? DurabilityArchiveCoder.encode(envelope.archive)
    }

    /// Convenience: write the full export to a file URL atomically with OS file protection.
    public func export(to url: URL, now: Date = Date()) async throws {
        let data = try await exportData(now: now)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }

    /// Password-encrypt the full export with the existing AES-GCM envelope. SEC-061: this is the
    /// DEFAULT app-facing export path — the unencrypted full export contains raw bank-message text, so any
    /// artifact leaving the device must go through here rather than plaintext `exportData`.
    public func exportEncryptedData(password: String, now: Date = Date()) async throws -> Data {
        let plaintext = try await exportData(now: now)
        return try EncryptedExportCoder.verifiedExport(plaintext, password: password)
    }

    // MARK: - Privacy ledger section

    static let ledgerColumns = ["date", "kind", "detail", "destination"]

    private func privacyLedgerCSV(_ events: [DataEgressEvent]) -> String {
        var out = Self.ledgerColumns.joined(separator: ",") + "\n"
        for e in events.sorted(by: { $0.date < $1.date }) {
            out += [
                csv(SyncDate.string(e.date)),
                csv(e.kind.rawValue),
                csv(e.detail ?? ""),
                csv(e.destination ?? "")
            ].joined(separator: ",") + "\n"
        }
        return out
    }

    /// Minimal RFC-4180 field escaping (mirrors `CSVBackupBundle`).
    private func csv(_ field: String) -> String {
        let escaped = field
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        if escaped.contains(",") || escaped.contains("\"") {
            return "\"" + escaped.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return escaped
    }
}

private struct LocalDataDurabilityEnvelope: Codable, Sendable {
    let marker: String
    let archive: DurabilityArchive
    let containsSampleData: Bool
    /// Diagnostic/privacy record preserved in the user's data-ownership artifact, but intentionally not
    /// a canonical financial-domain section and never restored into financial state.
    let privacyLedger: [DataEgressEvent]
}

struct ProtectedShare: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    let counts: [DurabilityDomainID: Int]
    let full: Bool
    let sample: Bool
}

extension LocalDataExportService {
    /// Calendar days are inclusive in the same time zone as reporting. Keep stable references,
    /// booked and original amounts and settlement flags. Never serialize free-text fields.
    func scopedShare(start: Date?, end: Date?, expenses: Bool, incomes: Bool,
                     schedules: Bool = false, accountID: UUID? = nil, calendar: Calendar = ReportingService.reportCalendar) async throws -> Data {
        let lower = start.map { calendar.startOfDay(for: $0) } ?? .distantPast
        let upper = end.flatMap { calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: $0)) }
        guard end == nil || upper != nil, lower < (upper ?? .distantFuture) else { throw BackupError.noBackupFound }
        let range = lower..<(upper ?? .distantFuture)
        try Task.checkCancellation()
        let rows = try await transactionsProvider().compactMap { row -> Transaction? in
            guard accountID == nil || row.accountId == accountID,
                  range.contains(row.date), row.linkedTransferId == nil,
                  (expenses && row.direction == .debit) || (incomes && row.direction == .credit) else { return nil }
            return Transaction(id: row.id, accountId: row.accountId, amount: row.amount,
                               originalAmount: row.originalAmount, direction: row.direction, date: row.date,
                               confidence: row.confidence, status: row.status,
                               excludedFromReports: row.excludedFromReports, isSampleData: row.isSampleData,
                               createdAt: row.date)
        }.sorted { $0.id.uuidString < $1.id.uuidString }
        var items: [RecurringItem] = []
        if schedules {
            guard let registry = durabilityRegistry,
                  let adapter = registry.adapters.first(where: { $0.descriptor.id == .recurringItems }) else {
                throw DurabilityArchiveError.missingAdapter(.recurringItems)
            }
            let payload = try await adapter.exportPayload()
            try await adapter.validateImport(payload)
            items = try DurabilityPayloadCoder.decode([RecurringItem].self, from: payload).value
                .filter { (accountID == nil || $0.accountId == accountID) && range.contains($0.nextDueDate) && $0.direction == .debit }
                .map { item in
                    RecurringItem(id: item.id, name: "", amount: item.amount, frequency: item.frequency,
                                  direction: item.direction, accountId: item.accountId, nextDueDate: item.nextDueDate,
                                  hijriRecurrence: item.hijriRecurrence, isActive: item.isActive, createdAt: item.nextDueDate)
                }
        }
        guard !rows.isEmpty || !items.isEmpty else { throw BackupError.noBackupFound }
        let ids = Set(rows.map(\.accountId)).union(items.compactMap(\.accountId))
        let accounts = try await accountsProvider().filter { ids.contains($0.id) }
            .map { Account(id: $0.id, name: "", type: $0.type, currency: $0.currency, isArchived: $0.isArchived) }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        guard Set(accounts.map(\.id)) == ids else { throw BackupError.referentialIntegrity }
        var archive = try DurabilityArchive.core(accounts: accounts, transactions: rows, createdAt: Date())
        if schedules {
            let payload = try DurabilityPayloadCoder.encode(items, recordCount: items.count)
            let section = DurabilitySection(id: .recurringItems, schemaVersion: 1,
                                            payload: payload, recordCount: items.count)
            archive = DurabilityArchive(createdAt: archive.createdAt, purpose: .scopedScheduleExport,
                                        sections: archive.sections + [section])
        }
        let data = try DurabilityArchiveCoder.encode(archive)
        guard try DurabilityArchiveCoder.decode(data) == archive else { throw BackupError.decodeFailed }
        if let durabilityRegistry { try await durabilityRegistry.validateArchive(data) }
        return data
    }

    private static var temporaryDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("GhawaziProtectedShares", isDirectory: true)
    }

    static func expireTemporaryExports(now: Date = Date()) {
        let keys: Set<URLResourceKey> = [.creationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: temporaryDirectory, includingPropertiesForKeys: Array(keys)) else { return }
        for url in files where url.pathExtension == "ghawazibackup" {
            guard UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  let attributes = try? url.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                  let created = attributes.creationDate, now.timeIntervalSince(created) >= 3600 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    func availableAccounts() async throws -> [Account] {
        try await accountsProvider().sorted { $0.localizedDisplayName.localizedStandardCompare($1.localizedDisplayName) == .orderedAscending }
    }

    func prepareShare(full: Bool, start: Date?, end: Date?, expenses: Bool, incomes: Bool,
                      schedules: Bool, password: String, accountID: UUID? = nil) async throws -> ProtectedShare {
        let plaintext: Data
        if full {
            plaintext = try await exportData()
        } else {
            plaintext = try await scopedShare(start: start, end: end, expenses: expenses, incomes: incomes,
                                              schedules: schedules, accountID: accountID)
        }
        let bytes = try EncryptedExportCoder.verifiedExport(plaintext, password: password)
        let archive = try DurabilityArchiveCoder.decode(Self.durabilityArchiveData(from: plaintext) ?? plaintext)
        let sample = try containsSampleData(in: archive)
        Self.expireTemporaryExports()
        try FileManager.default.createDirectory(at: Self.temporaryDirectory, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        let url = Self.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".ghawazibackup")
        do {
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            guard try ImportSizeGuard.readBackup(url) == bytes else { throw BackupError.decodeFailed }
            try Task.checkCancellation()
            return ProtectedShare(url: url, counts: Dictionary(uniqueKeysWithValues: archive.sections.map {
                ($0.id, $0.recordCount)
            }), full: full, sample: sample)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
