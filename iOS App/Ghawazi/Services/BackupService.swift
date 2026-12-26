// Backup/restore (free-tier, iCloud) and portable file export/import of the user's data set.
//
// TWO FORMATS, by purpose:
//  • iCloud backup/restore (v0.8.3) — `BackupSnapshot`: the **device-local** format. Uses the domain
//    `Account`/`Transaction` Codable directly (simplest; it only ever round-trips on the same device).
//  • File export/import (v0.8.5) — `ExportBundle`: the **portable, cross-platform** format. Uses the
//    `AccountWire`/`TransactionWire` records (flat fields, ISO dates) so an exported file is stable
//    across platforms and re-imports identically — including a bundle produced by the server's
//    `backup-export` function. Password-encrypted export (v0.10.3) wraps this same bundle later.
//
// DESIGN
// Both serialized forms and their coders (`BackupCoder`, `ExportCoder`) are pure and unit-testable
// with no iCloud. For iCloud, where the bytes live is abstracted behind `BackupDestination`; file
// export/import work against a user-chosen URL (Files app / share sheet via SwiftUI `.fileExporter`).
// `BackupService` only orchestrates: gather → encode → write, and read → decode → apply (upsert by id).
//
// The data set covers exactly what is persisted today (SchemaV2: accounts + transactions). New
// persisted entities extend both payloads additively; `formatVersion` guards compatibility so an
// older app refuses a newer file rather than silently dropping fields.
//
// Encrypted export (v0.10.3) wraps the same `ExportBundle` bytes in an AES-GCM envelope whose key is
// derived from a user password via PBKDF2 — the file is useless without the password.
//
// LP-5 (design decisions A + B): `Transaction.fieldProvenance` is an additive `Codable` field, so the
// device-local `BackupSnapshot` path (which encodes `[Transaction]` directly) round-trips it with no
// coder change here. The portable `ExportBundle` path goes through `TransactionWire`, which deliberately
// leaves it out (see `SyncService.swift`'s header) — audit metadata about which parser layer produced a
// field isn't portable/cross-platform data. Staged partial parses (`PendingParseStore`) are excluded from
// backup entirely (`isExcludedFromBackup`, set at write time) and never appear in a `BackupSnapshot` or
// `ExportBundle` — they are device-local scratch state, promoted to a real, backed-up `Transaction` once
// completed.
import Foundation
import CryptoKit
import CommonCrypto
import Security

// MARK: - Shared JSON coders (PERF-195)

/// One `JSONEncoder`/`JSONDecoder` pair reused across the backup/export coders instead of allocating a
/// fresh instance per encode/decode call. The encoder pins `.sortedKeys` so output stays byte-stable
/// (deterministic key order → clean iCloud diffs), matching the previous per-call configuration exactly.
/// `JSONEncoder`/`JSONDecoder` are value-semantics-free reference types but are safe to reuse serially
/// here; all callers are synchronous and don't mutate the shared configuration.
enum BackupJSON {
    static let sortedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    static let decoder = JSONDecoder()
}

// MARK: - Snapshot (the serialized backup payload)

/// A complete, portable copy of the user's local data set at a point in time.
///
/// `Account` and `Transaction` are already `Codable`, so the whole snapshot encodes to JSON with no
/// bespoke mapping. `formatVersion` is the schema gate for forward/backward compatibility.
public struct BackupSnapshot: Codable, Equatable, Sendable {
    /// The format this build writes. Bump when the payload shape changes in a non-additive way.
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let createdAt: Date
    public let accounts: [Account]
    public let transactions: [Transaction]

    public init(
        accounts: [Account],
        transactions: [Transaction],
        createdAt: Date = Date(),
        formatVersion: Int = BackupSnapshot.currentFormatVersion
    ) {
        self.formatVersion = formatVersion
        self.createdAt = createdAt
        self.accounts = accounts
        self.transactions = transactions
    }

    public var isEmpty: Bool { accounts.isEmpty && transactions.isEmpty }
}

// MARK: - Pure coder

/// Encodes/decodes a `BackupSnapshot` to/from JSON. Pure and deterministic (`.sortedKeys` so the
/// same data set always produces byte-identical output — clean iCloud diffs and easy comparison).
/// The default date strategy (seconds since reference date) round-trips dates exactly.
public enum BackupCoder {
    public static func encode(_ snapshot: BackupSnapshot) throws -> Data {
        try BackupJSON.sortedEncoder.encode(snapshot)   // PERF-195: shared sorted-keys encoder
    }

    /// Decode a snapshot, rejecting a backup written by a newer app (`formatVersion` ahead of ours)
    /// rather than risk dropping fields this build doesn't understand.
    public static func decode(_ data: Data) throws -> BackupSnapshot {
        guard data.count <= ExportCoder.maxDecodedBytes else { throw BackupError.decodeFailed }   // SEC-72
        let snapshot: BackupSnapshot
        do {
            snapshot = try BackupJSON.decoder.decode(BackupSnapshot.self, from: data)
        } catch {
            throw BackupError.decodeFailed
        }
        guard snapshot.formatVersion <= BackupSnapshot.currentFormatVersion else {
            throw BackupError.unsupportedFormatVersion(snapshot.formatVersion)
        }
        return snapshot
    }
}

// MARK: - Errors

public enum BackupError: Error, Equatable, Sendable {
    /// No iCloud ubiquity container is available (user not signed into iCloud, or entitlement absent).
    case iCloudUnavailable
    /// The backup was written by a newer app version whose format this build can't safely read.
    case unsupportedFormatVersion(Int)
    /// `restore()` found no backup at the destination.
    case noBackupFound
    /// The destination bytes could not be decoded into a snapshot.
    case decodeFailed
    /// An explicit settlement status is unsupported; reject the complete import rather than invent
    /// a posted movement or silently omit the row. Missing/empty legacy status remains compatible.
    case unsupportedTransactionStatus
    /// An encrypted export/import was attempted with an empty password.
    case emptyPassword
    /// An encrypted EXPORT was attempted with a password below the minimum strength policy (SEC-24).
    /// Decrypt/import never throws this — a legacy file written under a weaker policy must still open.
    case weakPassword
    /// Decryption failed: the password is wrong (GCM authentication failed) or the file was tampered with.
    case wrongPassword
    /// Encryption itself failed (should not happen for valid inputs).
    case encryptionFailed
    /// The auto-backup encryption toggle is ON but the Keychain backup key could not be created/read
    /// (e.g. device locked before first unlock) so the bundle could not be (de)encrypted (SEC-08).
    case keychainUnavailable
    /// SEC-079/080 — the imported snapshot failed validation (e.g. a transaction references an account
    /// present in neither the snapshot nor the store). Rejected as a whole BEFORE any store write.
    case referentialIntegrity
    /// SEC-081 — the import declares more accounts or transactions than a single restore may carry, so a
    /// crafted file can't exhaust memory/storage. Rejected as a whole BEFORE any store write.
    case importTooLarge
    /// D-12 — the auto-backup encryption toggle is ON (`isEncryptionEnabled`) but NO key provider was
    /// wired at all (distinct from `.keychainUnavailable`, where a provider exists but couldn't read/write
    /// its Keychain item right now). Thrown BEFORE anything is written, so `backUp()` never silently falls
    /// through to the plaintext branch when encryption was promised.
    case encryptionNotConfigured
}

// MARK: - E-16: bilingual-ready localized messages

extension BackupError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .iCloudUnavailable:
            return String(localized: "backup.error.iCloudUnavailable",
                           defaultValue: "iCloud isn't available right now. Backup will use this device instead.")
        case .unsupportedFormatVersion:
            return String(localized: "backup.error.unsupportedFormatVersion",
                           defaultValue: "This backup was made by a newer version of Ghawazi. Update the app to open it.")
        case .noBackupFound:
            return String(localized: "backup.error.noBackupFound",
                           defaultValue: "No backup was found.")
        case .decodeFailed:
            return String(localized: "backup.error.decodeFailed",
                           defaultValue: "This file doesn't look like a Ghawazi backup, or it's damaged.")
        case .unsupportedTransactionStatus:
            return String(localized: "backup.error.unsupportedTransactionStatus",
                           defaultValue: "This backup contains a transaction status this version can't read. Update Ghawazi before importing it.")
        case .emptyPassword:
            return String(localized: "backup.error.emptyPassword",
                           defaultValue: "Enter a passphrase.")
        case .weakPassword:
            return String(localized: "backup.error.weakPassword",
                           defaultValue: "Use at least 8 characters.")
        case .wrongPassword:
            return String(localized: "backup.error.wrongPassword",
                           defaultValue: "That passphrase doesn't open this file. Check it and try again — the file itself is intact.")
        case .encryptionFailed:
            return String(localized: "backup.error.encryptionFailed",
                           defaultValue: "Couldn't encrypt this backup. Try again.")
        case .keychainUnavailable:
            return String(localized: "backup.error.keychainUnavailable",
                           defaultValue: "Ghawazi couldn't reach its secure storage right now. Unlock your iPhone and try again.")
        case .referentialIntegrity:
            return String(localized: "backup.error.referentialIntegrity",
                           defaultValue: "This backup file looks damaged or tampered with, so nothing was changed.")
        case .importTooLarge:
            return String(localized: "backup.error.importTooLarge",
                           defaultValue: "This backup has more records than can be safely restored at once.")
        case .encryptionNotConfigured:
            return String(localized: "backup.error.encryptionNotConfigured",
                           defaultValue: "Backup encryption couldn't be set up on this device, so nothing was backed up.")
        }
    }
}

// MARK: - Portable export bundle (v0.8.5 — cross-platform file format)

/// A portable copy of the data set for user-initiated file export/import (data ownership).
///
/// Unlike `BackupSnapshot` (device-local, domain Codable), this uses the `AccountWire`/`TransactionWire`
/// records — the same flat, ISO-dated shape the sync layer (v0.8.4) and the server's `backup-export`
/// function speak — so an export file is platform-neutral and re-imports byte-for-byte the same data.
/// Raw message text is intentionally NOT included (it stays device-local for retention control).
public struct ExportBundle: Codable, Equatable, Sendable {
    /// Bump when the bundle shape changes non-additively; the server keeps `EXPORT_FORMAT_VERSION` in step.
    public static let currentFormatVersion = 1

    public let formatVersion: Int
    public let exportedAt: String // ISO8601
    public let accounts: [AccountWire]
    public let transactions: [TransactionWire]

    public init(
        accounts: [AccountWire],
        transactions: [TransactionWire],
        exportedAt: String,
        formatVersion: Int = ExportBundle.currentFormatVersion
    ) {
        self.formatVersion = formatVersion
        self.exportedAt = exportedAt
        self.accounts = accounts
        self.transactions = transactions
    }

    public var isEmpty: Bool { accounts.isEmpty && transactions.isEmpty }
}

/// Encodes/decodes an `ExportBundle`, rejecting a newer-format file rather than dropping fields.
public enum ExportCoder {
    public static func encode(_ bundle: ExportBundle) throws -> Data {
        try BackupJSON.sortedEncoder.encode(bundle)   // PERF-195: shared sorted-keys encoder
    }

    /// SEC-72: hard cap on a decoded backup payload before `JSONDecoder` materializes it, so a crafted
    /// (or decompression-bombed) file can't OOM the app. 128 MB is far above any realistic personal ledger.
    static let maxDecodedBytes = 128 * 1024 * 1024

    public static func decode(_ data: Data) throws -> ExportBundle {
        guard data.count <= maxDecodedBytes else { throw BackupError.decodeFailed }
        let bundle: ExportBundle
        do {
            bundle = try BackupJSON.decoder.decode(ExportBundle.self, from: data)
        } catch {
            throw BackupError.decodeFailed
        }
        guard bundle.formatVersion <= ExportBundle.currentFormatVersion else {
            throw BackupError.unsupportedFormatVersion(bundle.formatVersion)
        }
        guard bundle.transactions.allSatisfy({ $0.resolvedSettlementStatus != nil }) else {
            throw BackupError.unsupportedTransactionStatus
        }
        return bundle
    }
}

// MARK: - CSV backup bundle (SEC-08 / D2 — human-readable default for auto-backups)

/// The DEFAULT automatic local/iCloud backup artifact: a PLAINTEXT, human-readable bundle holding one
/// CSV per entity. Replaces the old plaintext JSON snapshot (SEC-08) with something a user can open and
/// read in any spreadsheet, while keeping restore lossless.
///
/// We deliberately avoid a binary Zip container (no third-party dependency, and the bytes stay
/// inspectable). Instead the bundle is a single self-describing text document: a marker line, then one
/// `### <name>.csv` section per entity. Each section is ordinary RFC-4180-style CSV with a header row.
/// New entity types extend the bundle additively as new sections; an unknown section is ignored on
/// read, and a missing section is treated as empty — so older and newer builds interoperate.
///
/// SEC-089: a `v2` bundle additionally carries a `### manifest.csv` section holding a SHA-256 of every
/// data section, so tampering with an individual section is detectable on restore. It is version-gated,
/// not a rewrite: a `v2` file MUST carry a valid manifest (a stripped manifest is itself flagged as
/// tampering), while a legacy `v1` file has no manifest and decodes exactly as before.
///
/// This is the DEVICE-LOCAL recovery artifact (iCloud-private / Application Support), so unlike the
/// cross-platform `ExportBundle` it DOES carry each transaction's `rawMessage` — restore must be
/// lossless (D2: "restore correctness takes priority"), and the raw text never leaves the user's own
/// device/iCloud. (The portable file export still omits raw text via `ExportBundle`.)
public enum CSVBackupBundle {
    /// First line of every CSV bundle this build WRITES; lets `BackupService` auto-detect the format on
    /// restore. SEC-089: bumped to `v2` (adds the per-section SHA-256 manifest). Same byte length as the
    /// legacy marker, so the prefix sniff in `bundleVersion` reads either. Callers that re-frame the bundle
    /// (e.g. `LocalDataExportService`) reference this constant, so they follow the bump automatically.
    public static let marker = "GHAWAZI-CSV-BACKUP v2"

    /// SEC-089: the pre-manifest marker, still RECOGNIZED on read so a backup written before v2 restores
    /// unchanged (no manifest expected). Never written by this build.
    public static let legacyMarkerV1 = "GHAWAZI-CSV-BACKUP v1"

    static let accountsSection = "accounts.csv"
    static let transactionsSection = "transactions.csv"
    /// SEC-089: section holding the per-section SHA-256 integrity manifest (present in v2 bundles only).
    static let manifestSection = "manifest.csv"
    private static let manifestColumns = ["section", "sha256"]

    // MARK: Encode

    /// Encode a snapshot into the plaintext CSV bundle (deterministic field order, UTF-8).
    ///
    /// SEC-089: writes the `v2` marker and appends a `### manifest.csv` section with a SHA-256 of each
    /// data section, so an edit to any individual section is detected on decode. Additive — the accounts
    /// and transactions sections are byte-identical to the v1 layout; the manifest is an extra trailing
    /// section older readers ignore.
    public static func encode(_ snapshot: BackupSnapshot) -> Data {
        let accounts = snapshot.accounts.map { AccountWire($0) }
        let accountsCSVText = accountsCSV(accounts)
        let transactionsCSVText = transactionsCSV(snapshot.transactions)

        var out = marker + "\n"
        out += "### " + accountsSection + "\n"
        out += accountsCSVText
        out += "### " + transactionsSection + "\n"
        out += transactionsCSVText
        out += "### " + manifestSection + "\n"
        out += manifestCSV([
            (accountsSection, accountsCSVText),
            (transactionsSection, transactionsCSVText)
        ])
        return Data(out.utf8)
    }

    /// True if `data` looks like a CSV bundle this build can read (cheap marker sniff, no full parse) —
    /// either the current `v2` marker or the legacy `v1` one (SEC-089).
    public static func isCSVBundle(_ data: Data) -> Bool {
        bundleVersion(data) != nil
    }

    /// SEC-089: the bundle format version from the marker line — `2` (with manifest), `1` (legacy, no
    /// manifest), or `nil` when the bytes are not a CSV bundle. `v2`/`v1` share a length, so a single
    /// prefix read classifies either; the full-export marker (D-03) is a different length so it gets its
    /// own prefix check.
    static func bundleVersion(_ data: Data) -> Int? {
        if let head = String(data: data.prefix(marker.utf8.count), encoding: .utf8) {
            if head == marker { return 2 }
            if head == legacyMarkerV1 { return 1 }
        }
        // D-03 — a full local export (`LocalDataExportService`) is structurally a v2 CSV bundle (same
        // manifest + accounts/transactions sections) with only its leading marker line swapped and an
        // extra IGNORED `privacy-ledger.csv` section appended, so a file the user saved via "Export all my
        // data" can be RESTORED like any other backup file instead of failing to decode.
        let fullExportMarker = LocalDataExportService.marker
        if let head = String(data: data.prefix(fullExportMarker.utf8.count), encoding: .utf8),
           head == fullExportMarker {
            return 2
        }
        return nil
    }

    // MARK: Decode

    /// Decode a CSV bundle back into a snapshot. Unparsable rows are dropped (best-effort restore),
    /// unknown sections are ignored, and missing sections become empty — restore correctness first.
    public static func decode(_ data: Data) throws -> BackupSnapshot {
        try decodeReporting(data).snapshot
    }

    /// D-14 — like `decode`, but also reports how many CSV rows were PRESENT vs successfully PARSED for
    /// each section, so a restore UI can tell the user "restored N of M" when some rows were dropped as
    /// unparsable (the `compactMap` below is a deliberately best-effort restore — one bad row must not
    /// fail the whole file — but that used to make partial data loss invisible). `decode` above delegates
    /// here and discards the counts, so every existing caller/test is unaffected.
    public static func decodeReporting(
        _ data: Data
    ) throws -> (snapshot: BackupSnapshot, accountsTotal: Int, transactionsTotal: Int) {
        guard let text = String(data: data, encoding: .utf8), let version = bundleVersion(data) else {
            throw BackupError.decodeFailed
        }
        let sections = splitSections(text)
        // SEC-089: a v2 bundle carries a per-section SHA-256 manifest — verify every listed section hashes
        // to its recorded digest, and REQUIRE the manifest so it can't be stripped to bypass the check.
        // A legacy v1 bundle predates the manifest and skips verification (backward compatible).
        try verifyManifest(sections, requireManifest: version >= 2)
        // Status is a money-movement boundary. Preflight every row before best-effort decoding so an
        // unsupported newer status cannot become posted or disappear from a partial snapshot.
        if let body = sections[transactionsSection] {
            for row in parseRows(body, expectedColumns: transactionColumns) {
                if let status = row["status"], !status.isEmpty,
                   TransactionStatus(rawValue: status) == nil {
                    throw BackupError.unsupportedTransactionStatus
                }
            }
        }
        let accountsTotal = sections[accountsSection].map(rowCount) ?? 0
        let transactionsTotal = sections[transactionsSection].map(rowCount) ?? 0
        let accounts = sections[accountsSection].map { decodeAccounts($0) } ?? []
        let transactions = try sections[transactionsSection].map { try decodeTransactions($0) } ?? []
        return (BackupSnapshot(accounts: accounts, transactions: transactions), accountsTotal, transactionsTotal)
    }

    /// D-14: number of data rows in a CSV section body (rows after the header line), without decoding
    /// them — used only to REPORT how many rows were present vs. successfully parsed.
    private static func rowCount(_ body: String) -> Int {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init).filter { !$0.isEmpty }
        return max(0, lines.count - 1)
    }

    // MARK: Integrity manifest (SEC-089)

    /// SEC-089: build the `### manifest.csv` body — one `section,sha256` row per data section, hashed over
    /// the section's canonical body (see `sectionHashInput`). The manifest never lists itself.
    private static func manifestCSV(_ sections: [(name: String, csvText: String)]) -> String {
        var lines = [manifestColumns.joined(separator: ",")]
        lines.reserveCapacity(sections.count + 1)
        for section in sections {
            lines.append([csv(section.name), csv(sha256Hex(sectionHashInput(section.csvText)))].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// SEC-089: verify the per-section SHA-256 manifest. When `requireManifest` (a v2 bundle) the manifest
    /// MUST be present and every section it lists must exist and hash to its recorded digest — a missing,
    /// empty, or altered section throws `.decodeFailed` (tamper detected). A v1 bundle carries no manifest,
    /// so `requireManifest` is false and an absent manifest is simply nothing to check.
    private static func verifyManifest(_ sections: [String: String], requireManifest: Bool) throws {
        guard let manifestBody = sections[manifestSection] else {
            if requireManifest { throw BackupError.decodeFailed }   // v2 must carry its integrity manifest
            return                                                   // v1: no manifest, nothing to verify
        }
        let entries = parseRows(manifestBody, expectedColumns: manifestColumns)
        guard !entries.isEmpty else { throw BackupError.decodeFailed }   // v2 manifest present but empty/garbled
        for row in entries {
            guard let name = row["section"], let expected = row["sha256"],
                  !name.isEmpty, !expected.isEmpty else { throw BackupError.decodeFailed }
            guard let body = sections[name] else { throw BackupError.decodeFailed }   // listed section removed
            guard sha256Hex(sectionHashInput(body)) == expected else { throw BackupError.decodeFailed }   // altered
        }
    }

    /// SEC-089: canonical bytes a section is hashed over — the body with any trailing CR/LF stripped. A
    /// section's reconstructed body from `splitSections` gains a trailing empty line when it is the LAST
    /// section in the file (the closing newline) but not when it sits in the middle; stripping trailing
    /// line breaks makes the digest position-independent so encode and decode agree. Blank trailing lines
    /// carry no CSV rows, so this normalization can't hide a meaningful edit.
    private static func sectionHashInput(_ body: String) -> String {
        var slice = Substring(body)
        while let last = slice.last, last == "\n" || last == "\r" { slice = slice.dropLast() }
        return String(slice)
    }

    /// SEC-089: lowercase-hex SHA-256 of a UTF-8 string (CryptoKit).
    private static func sha256Hex(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Section framing

    private static func splitSections(_ text: String) -> [String: String] {
        var sections: [String: String] = [:]
        var currentName: String?
        var currentLines: [String] = []

        func flush() {
            if let name = currentName {
                sections[name] = currentLines.joined(separator: "\n")
            }
            currentLines = []
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            // SEC-089/D-03: skip any recognized marker line (v2, legacy v1, or the full-export marker).
            if line == marker || line == legacyMarkerV1 || line == LocalDataExportService.marker { continue }
            if line.hasPrefix("### ") {
                flush()
                currentName = String(line.dropFirst(4)).trimmingCharacters(in: .whitespaces)
            } else if currentName != nil {
                currentLines.append(line)
            }
        }
        flush()
        return sections
    }

    // MARK: Accounts CSV

    private static let accountColumns = ["id", "name", "bankName", "type", "currencyCode", "currencyScale", "isArchived"]

    private static func accountsCSV(_ rows: [AccountWire]) -> String {
        // PERF-220: accumulate lines in an array and `join` once instead of `out += …` per row, which is
        // O(n²) as the growing String is recopied each append. Byte-for-byte identical to the old output:
        // header line, then one row line each, all separated by "\n" with a single trailing newline.
        var lines: [String] = [accountColumns.joined(separator: ",")]
        lines.reserveCapacity(rows.count + 1)
        for a in rows {
            lines.append([
                csv(a.id), csv(a.name), csv(a.bankName ?? ""), csv(a.type),
                csv(a.currencyCode), csv(String(a.currencyScale)), csv(String(a.isArchived))
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func decodeAccounts(_ body: String) -> [Account] {
        parseRows(body, expectedColumns: accountColumns).compactMap { f in
            guard let uuid = UUID(uuidString: f["id"] ?? ""),
                  let type = AccountType(rawValue: f["type"] ?? "") else { return nil }
            let scale = Int(f["currencyScale"] ?? "") ?? 0
            let bank = (f["bankName"]?.isEmpty == false) ? f["bankName"] : nil
            return Account(
                id: uuid,
                name: f["name"] ?? "",
                bankName: bank,
                type: type,
                currency: Currency(code: f["currencyCode"] ?? "", minorUnitScale: scale),
                isArchived: (f["isArchived"] ?? "") == "true"
            )
        }
    }

    // MARK: Transactions CSV

    /// `rawMessage` is the LAST column: this is the device-local artifact, so the raw source text is
    /// preserved for a lossless restore (D2). Appending it keeps older readers (which key by header)
    /// happy and the human-readable columns up front.
    // `currencyScale` (INF#44) and `status` (INF#41) round-trip so a restored ledger keeps the exact
    // scale it was written with and a `.reversed` row keeps its status. Both are read by header name
    // (parseRows keys off the file's own header), so older backups lacking them still restore — the
    // reader falls back to the code's known scale and `.posted`. `rawMessage` stays LAST.
    //
    // bug-21: the user-editable fields (`location`, `excludedFromReports`, `isBusiness`, `reference`,
    // `linkedTransferId`, `tags`, `splits`) also round-trip so an export→import cycle no longer silently
    // resets them to nil/false/[]. `tags` and `splits` are JSON-encoded into a single field (the CSV
    // escaping handles embedded commas/quotes). All are read by header name, so older backups lacking
    // them still restore with the model defaults. `rawMessage` stays LAST.
    // Fabricated-data honesty flag: `isSampleData` rides along with the other user-editable/derived
    // flags (read by header name, so a legacy bundle without it decodes as `false` — i.e. "real data").
    // Kept out of the LAST position (which stays reserved for `rawMessage`) — see the bug-21 note below.
    private static let transactionColumns = [
        "id", "accountId", "amountMinor", "currencyCode", "currencyScale", "direction", "occurredAt",
        "merchantName", "categoryId", "confidenceLevel", "confidenceScore", "status", "note", "createdAt",
        "location", "excludedFromReports", "isBusiness", "reference", "linkedTransferId", "tags", "splits",
        "isSampleData", "originalAmountMinor", "originalCurrencyCode", "originalCurrencyScale", "rawMessage"
    ]

    private static func transactionsCSV(_ rows: [Transaction]) -> String {
        // PERF-220: same array-join approach as `accountsCSV` to avoid O(n²) String growth on large
        // ledgers. Byte-for-byte identical to the old `out += …` output (header + one row per line, "\n"
        // separated, single trailing newline).
        var lines: [String] = [transactionColumns.joined(separator: ",")]
        lines.reserveCapacity(rows.count + 1)
        for transaction in rows {
            let t = TransactionWire(transaction)
            lines.append([
                csv(t.id), csv(t.accountId), csv(String(t.amountMinor)), csv(t.currencyCode),
                csv(String(transaction.amount.currency.minorUnitScale)),
                csv(t.direction), csv(t.occurredAt), csv(t.merchantName ?? ""), csv(t.categoryId ?? ""),
                csv(t.confidenceLevel), csv(String(t.confidenceScore)), csv(transaction.status.rawValue),
                // SEC-02: write the FULL domain note, not the egress-clamped wire note. The 2000-char clamp
                // is an egress/PII bound for the sync wire; the device-local CSV backup must be lossless.
                csv(transaction.note ?? ""), csv(t.createdAt),
                csv(transaction.location ?? ""), csv(String(transaction.excludedFromReports)),
                csv(String(transaction.isBusiness)), csv(transaction.reference ?? ""),
                csv(transaction.linkedTransferId?.uuidString ?? ""),
                csv(encodeJSONField(transaction.tags)), csv(encodeJSONField(transaction.splits)),
                csv(String(transaction.isSampleData)),
                csv(transaction.originalAmount.map { String($0.amountMinor) } ?? ""),
                csv(transaction.originalAmount?.currency.code ?? ""),
                csv(transaction.originalAmount.map { String($0.currency.minorUnitScale) } ?? ""),
                csv(transaction.rawMessage ?? "")
            ].joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// bug-21: JSON-encode a Codable value (tags array / optional splits) into a single CSV field, or
    /// "" when the value is empty/nil so the field stays compact and older readers treat it as absent.
    private static func encodeJSONField<T: Encodable>(_ value: T?) -> String {
        guard let value else { return "" }
        if let array = value as? [String], array.isEmpty { return "" }
        guard let data = try? JSONEncoder().encode(value) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    private static func decodeTransactions(_ body: String) throws -> [Transaction] {
        try parseRows(body, expectedColumns: transactionColumns).compactMap { f in
            let settlementStatus: TransactionStatus
            if let status = f["status"], !status.isEmpty {
                guard let known = TransactionStatus(rawValue: status) else {
                    throw BackupError.unsupportedTransactionStatus
                }
                settlementStatus = known
            } else { settlementStatus = .posted }
            guard let uuid = UUID(uuidString: f["id"] ?? ""),
                  let account = UUID(uuidString: f["accountId"] ?? ""),
                  let amountMinor = Int64(f["amountMinor"] ?? ""),
                  let dir = TransactionDirection(rawValue: f["direction"] ?? ""),
                  let level = ConfidenceLevel(rawValue: f["confidenceLevel"] ?? "") else { return nil }
            // SEC-28: don't drop a whole transaction (and its amount) just because one date column uses a
            // non-canonical form. Parse each date leniently (ISO8601 with/without fractions, then a
            // date-only fallback). If ONE date is still unparsable, borrow the other so the row survives;
            // only a row with NEITHER date parseable is dropped as truly corrupt.
            let parsedOccurred = lenientDate(f["occurredAt"])
            let parsedCreated = lenientDate(f["createdAt"])
            guard let occurred = parsedOccurred ?? parsedCreated,
                  let created = parsedCreated ?? parsedOccurred else { return nil }
            let merchant = (f["merchantName"]?.isEmpty == false) ? f["merchantName"] : nil
            let note = (f["note"]?.isEmpty == false) ? f["note"] : nil
            let raw = (f["rawMessage"]?.isEmpty == false) ? f["rawMessage"] : nil
            let categoryId = (f["categoryId"]?.isEmpty == false) ? UUID(uuidString: f["categoryId"]!) : nil
            // bug-21: read user-editable fields by header name; older backups lacking them fall back to
            // the model defaults (nil / false / []).
            let location = (f["location"]?.isEmpty == false) ? f["location"] : nil
            let reference = (f["reference"]?.isEmpty == false) ? f["reference"] : nil
            let linkedTransferId = (f["linkedTransferId"]?.isEmpty == false) ? UUID(uuidString: f["linkedTransferId"]!) : nil
            let tags = decodeJSONField([String].self, f["tags"]) ?? []
            let splits = decodeJSONField([TransactionSplit].self, f["splits"])
            let code = f["currencyCode"] ?? ""
            // INF#44/#41: honor the persisted scale and status when present; legacy backups fall back to
            // the code's known scale and `.posted`.
            let currency: Currency = {
                if let s = f["currencyScale"], let scale = Int(s) {
                    return Currency(code: code, minorUnitScale: scale)
                }
                return Currency(code: code)
            }()
            let original: Money?
            let originalMinor = f["originalAmountMinor"] ?? ""
            let originalCode = f["originalCurrencyCode"] ?? ""
            let originalScale = f["originalCurrencyScale"] ?? ""
            if originalMinor.isEmpty && originalCode.isEmpty && originalScale.isEmpty {
                original = nil
            } else {
                guard let minor = Int64(originalMinor), minor > 0,
                      let scale = Int(originalScale), Currency.scaleRange.contains(scale),
                      originalCode.count == 3, originalCode.utf8.allSatisfy({ (65...90).contains($0) }),
                      Currency(validatingCode: originalCode).map({ $0.minorUnitScale == scale }) ?? true
                else { throw BackupError.decodeFailed }
                original = Money(amountMinor: minor, currency: Currency(code: originalCode, minorUnitScale: scale))
            }
            return Transaction(
                id: uuid,
                accountId: account,
                amount: Money(amountMinor: amountMinor, currency: currency),
                originalAmount: original,
                direction: dir,
                date: occurred,
                merchantName: merchant,
                categoryId: categoryId,
                confidence: Confidence(level: level, score: Double(f["confidenceScore"] ?? "") ?? 0),
                status: settlementStatus,
                note: note,
                location: location,
                rawMessage: raw,
                excludedFromReports: (f["excludedFromReports"] ?? "") == "true",
                isBusiness: (f["isBusiness"] ?? "") == "true",
                // Fabricated-data honesty flag: absent in a legacy bundle (no column) → `false`, correct
                // for real data written before this flag existed.
                isSampleData: (f["isSampleData"] ?? "") == "true",
                tags: tags,
                splits: splits,
                reference: reference,
                linkedTransferId: linkedTransferId,
                createdAt: created
            )
        }
    }

    /// bug-21: reverse of `encodeJSONField` — decode a JSON-encoded CSV field back to its Codable value,
    /// or nil when the field is empty/absent/unparsable (best-effort restore; caller supplies the default).
    private static func decodeJSONField<T: Decodable>(_ type: T.Type, _ field: String?) -> T? {
        guard let field, !field.isEmpty, let data = field.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// SEC-28: date-only fallback formatter (`yyyy-MM-dd`, UTC, POSIX locale) for a hand-edited/truncated
    /// timestamp that lost its time component. POSIX locale keeps parsing independent of the device region.
    private static let dateOnly: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// SEC-28: lenient date parse for backup restore — canonical ISO8601 (with/without fractional seconds
    /// via `SyncDate`) first, then a date-only fallback. Returns nil only when the string is truly
    /// unparsable, so a non-canonical-but-recoverable date no longer discards the whole transaction row.
    private static func lenientDate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        if let iso = SyncDate.date(string) { return iso }
        return dateOnly.date(from: string)
    }

    // MARK: CSV primitives (RFC-4180 minimal: quote when needed; double embedded quotes)

    /// Map a CSV body (header row + data rows) to per-row column→value dictionaries keyed by the
    /// FILE's header, so column reordering or additions in a future bundle still read correctly.
    private static func parseRows(_ body: String, expectedColumns: [String]) -> [[String: String]] {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            .filter { !$0.isEmpty }
        guard let headerLine = lines.first else { return [] }
        let header = parseLine(headerLine)
        return lines.dropFirst().map { line in
            let values = parseLine(line)
            var dict: [String: String] = [:]
            for (i, key) in header.enumerated() where i < values.count {
                dict[key] = unescape(values[i])
            }
            return dict
        }
    }

    /// Escape a field for a SINGLE physical line. We backslash-escape CR/LF (and the backslash itself)
    /// so a multiline `rawMessage` never spills across the line-based section/row reader, then apply the
    /// usual RFC-4180 quoting for embedded commas/quotes. `unescape` reverses the CR/LF escaping.
    private static func csv(_ field: String) -> String {
        let escaped = field
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
        if escaped.contains(",") || escaped.contains("\"") {
            return "\"" + escaped.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return escaped
    }

    private static func unescape(_ field: String) -> String {
        // Reverse `csv`'s control-char escaping (quote/comma handling already done by `parseLine`).
        var out = ""
        let chars = Array(field)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count {
                switch chars[i + 1] {
                case "n": out.append("\n"); i += 2; continue
                case "r": out.append("\r"); i += 2; continue
                case "\\": out.append("\\"); i += 2; continue
                default: break
                }
            }
            out.append(chars[i]); i += 1
        }
        return out
    }

    private static func parseLine(_ line: String) -> [String] {
        var fields: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inQuotes {
                if c == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        current.append("\""); i += 1
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(c)
                }
            } else if c == "\"" {
                inQuotes = true
            } else if c == "," {
                fields.append(current); current = ""
            } else {
                current.append(c)
            }
            i += 1
        }
        fields.append(current)
        return fields
    }
}

// MARK: - Encrypted export (v0.10.3 — password-protected file)

/// The on-disk shape of a password-encrypted export: AES-GCM ciphertext plus the parameters needed to
/// re-derive the key from the password. The password and the derived key are never stored — only the
/// random `salt`, the KDF `iterations`, and the `combined` AES-GCM box (nonce ‖ ciphertext ‖ tag).
/// Anyone holding the file but not the password gets nothing: the wrong password derives a wrong key
/// and GCM authentication fails on open.
public struct EncryptedExportEnvelope: Codable, Equatable, Sendable {
    /// Bump if the envelope shape or crypto choices change non-additively.
    /// v2 (SEC-066) binds the header (version, kdf, iterations, salt) as AES-GCM AAD so tampering with a
    /// header field breaks decryption. v1 files (no AAD) still open via the legacy branch in `decrypt`.
    public static let currentFormatVersion = 2

    public let formatVersion: Int
    public let kdf: String          // key-derivation identifier, e.g. "PBKDF2-HMAC-SHA256"
    public let iterations: Int      // PBKDF2 work factor (stored so older files still open)
    public let salt: Data           // random per export (base64 in JSON)
    public let combined: Data       // AES-GCM combined box: nonce ‖ ciphertext ‖ tag

    public init(formatVersion: Int, kdf: String, iterations: Int, salt: Data, combined: Data) {
        self.formatVersion = formatVersion
        self.kdf = kdf
        self.iterations = iterations
        self.salt = salt
        self.combined = combined
    }
}

/// Encrypts/decrypts export bytes under a password. Pure and unit-testable (no I/O): the caller
/// provides the plaintext `ExportBundle` bytes and gets the envelope bytes back, and vice versa.
public enum EncryptedExportCoder {
    static func verifiedExport(_ plaintext: Data, password: String) throws -> Data {
        guard plaintext.count <= ImportSizeGuard.maxDecodedBytes else { throw BackupError.importTooLarge }
        try Task.checkCancellation()
        let data = try encrypt(plaintext, password: password)
        guard data.count <= ImportSizeGuard.maxEncodedBytes else { throw BackupError.importTooLarge }
        try Task.checkCancellation()
        guard try decrypt(data, password: password) == plaintext else { throw BackupError.decodeFailed }
        try Task.checkCancellation()
        return data
    }

    /// PBKDF2 rounds. Set to OWASP's current guidance for PBKDF2-HMAC-SHA256 (SEC-09); high enough to
    /// make brute-forcing a weak password costly on modern hardware. The value is stored in each
    /// envelope (`iterations`) and read back on decrypt, so raising it never breaks older files — a
    /// 200k-iteration file written before this bump still opens via `envelope.iterations`.
    public static let defaultIterations = 600_000
    static let kdfName = "PBKDF2-HMAC-SHA256"
    static let saltByteCount = 16

    /// SEC-357: bounds on the KDF parameters read back from an UNTRUSTED envelope. `iterations` is fed to
    /// `CCKeyDerivationPBKDF` as a `UInt32`, so a crafted negative/oversized value would trap on the
    /// conversion, and a near-zero value would collapse the KDF work factor. Every export this app has
    /// ever written used at least six-figure iterations, so a floor of 1_000 rejects only crafted-weak
    /// envelopes while still opening any legitimate legacy file; the ceiling matches `UInt32` and also
    /// caps a decompression-bomb-style CPU exhaustion via an absurd iteration count.
    static let minEnvelopeIterations = 1_000
    static let maxEnvelopeIterations = Int(UInt32.max)

    /// Minimum password length enforced at the ENCRYPT boundary (SEC-24). The encrypted export is the
    /// only protection on a portable copy of the whole ledger, so the password is the security
    /// boundary — a 1-char or trivial password collapses AES-GCM strength to the password entropy
    /// regardless of KDF cost. Decrypt does NOT enforce this so files written under any older/weaker
    /// policy still open.
    public static let minPasswordLength = 8

    /// True when `password` satisfies the minimum policy for a NEW encrypted export. Surfaced for the
    /// export UI's strength gating (pair with an entropy meter); `encrypt` enforces the same rule.
    public static func isPasswordAcceptable(_ password: String) -> Bool {
        password.count >= minPasswordLength
    }

    /// Encrypt `plaintext` with a key derived from `password`. Each call uses a fresh random salt and
    /// nonce, so encrypting the same data twice yields different bytes.
    public static func encrypt(
        _ plaintext: Data,
        password: String,
        iterations: Int = defaultIterations
    ) throws -> Data {
        guard !password.isEmpty else { throw BackupError.emptyPassword }
        guard isPasswordAcceptable(password) else { throw BackupError.weakPassword }
        guard cryptoSelfTestPassed else { throw BackupError.encryptionFailed }   // SEC-075
        let salt = try randomBytes(saltByteCount)
        let key = deriveKey(password: password, salt: salt, iterations: iterations)

        // SEC-066: authenticate the header (version, kdf, iterations, salt) as AAD so a later edit to any
        // of those fields (e.g. an iteration-count downgrade) fails GCM open instead of silently applying.
        let version = EncryptedExportEnvelope.currentFormatVersion
        let aad = headerAAD(formatVersion: version, kdf: kdfName, iterations: iterations, salt: salt)
        let sealed: AES.GCM.SealedBox
        do { sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad) } catch { throw BackupError.encryptionFailed }
        guard let combined = sealed.combined else { throw BackupError.encryptionFailed }

        let envelope = EncryptedExportEnvelope(
            formatVersion: version,
            kdf: kdfName, iterations: iterations, salt: salt, combined: combined
        )
        return try BackupJSON.sortedEncoder.encode(envelope)   // PERF-195: shared sorted-keys encoder
    }

    /// Decrypt envelope bytes back to the plaintext. Throws `.wrongPassword` when the password is wrong
    /// or the file was tampered with (both surface as a GCM authentication failure), `.decodeFailed`
    /// for a non-envelope file, and `.unsupportedFormatVersion` for a newer envelope.
    public static func decrypt(_ data: Data, password: String) throws -> Data {
        guard !password.isEmpty else { throw BackupError.emptyPassword }
        guard cryptoSelfTestPassed else { throw BackupError.encryptionFailed }   // SEC-075

        guard data.count <= ImportSizeGuard.maxEncodedBytes else { throw BackupError.importTooLarge }
        let envelope: EncryptedExportEnvelope
        do { envelope = try BackupJSON.decoder.decode(EncryptedExportEnvelope.self, from: data) }
        catch { throw BackupError.decodeFailed }

        guard envelope.formatVersion <= EncryptedExportEnvelope.currentFormatVersion else {
            throw BackupError.unsupportedFormatVersion(envelope.formatVersion)
        }

        // SEC-357: reject an envelope whose decoded KDF parameters are out of range rather than trusting
        // them. A negative/oversized `iterations` would trap on the `UInt32` conversion inside `deriveKey`,
        // a near-zero one would gut the work factor, and an empty `salt` would drop the per-file binding —
        // none of which a legitimately-written file ever produces.
        guard envelope.iterations >= minEnvelopeIterations,
              envelope.iterations <= maxEnvelopeIterations,
              !envelope.salt.isEmpty else {
            throw BackupError.decodeFailed
        }

        guard envelope.combined.count <= ImportSizeGuard.maxDecodedBytes + 28 else { throw BackupError.importTooLarge }
        let key = deriveKey(password: password, salt: envelope.salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.combined)
            // SEC-066: v2+ envelopes bind the header as AAD; v1 (legacy) sealed without AAD. Reconstruct
            // the AAD from the envelope's own header — a tampered field yields a different AAD → open fails.
            if envelope.formatVersion >= 2 {
                let aad = headerAAD(formatVersion: envelope.formatVersion, kdf: envelope.kdf,
                                    iterations: envelope.iterations, salt: envelope.salt)
                return try AES.GCM.open(box, using: key, authenticating: aad)
            }
            return try AES.GCM.open(box, using: key)
        } catch {
            throw BackupError.wrongPassword
        }
    }

    // MARK: Crypto primitives

    /// SEC-075: one-time known-answer self-test run lazily on the first encrypt/decrypt. It seals a fixed
    /// plaintext under a fixed key + AAD, opens it back, and confirms the round-trip recovers the exact
    /// bytes — so a broken CryptoKit/platform crypto state (or a mis-linked AES-GCM) is caught before it
    /// can silently corrupt a real backup, rather than surfacing later as an unrecoverable file. Runs at
    /// most once per process (`static let` is lazy + thread-safe); on real hardware it always passes and
    /// is a no-op thereafter. A failure makes both entry points throw `.encryptionFailed`.
    static let cryptoSelfTestPassed: Bool = {
        let key = SymmetricKey(data: Data(repeating: 0x2A, count: 32))
        let plaintext = Data("GHAWAZI-SEC-075-SELFTEST".utf8)
        let aad = Data("selftest".utf8)
        do {
            let sealed = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
            guard let combined = sealed.combined else { return false }
            let opened = try AES.GCM.open(try AES.GCM.SealedBox(combined: combined),
                                          using: key, authenticating: aad)
            return opened == plaintext
        } catch {
            return false
        }
    }()

    /// SEC-066: canonical, deterministic AAD bytes for the envelope header. Any change to the encoded
    /// fields changes these bytes, so a tampered header can't authenticate against the sealed box.
    static func headerAAD(formatVersion: Int, kdf: String, iterations: Int, salt: Data) -> Data {
        var aad = Data("v=\(formatVersion)|kdf=\(kdf)|iter=\(iterations)|salt=".utf8)
        aad.append(salt)
        return aad
    }

    /// PBKDF2-HMAC-SHA256 → a 256-bit AES key. PBKDF2 (not raw SHA/HKDF) because it has a tunable work
    /// factor, which is what makes a human-chosen password expensive to brute-force.
    private static func deriveKey(password: String, salt: Data, iterations: Int) -> SymmetricKey {
        var passwordBytes = Array(password.utf8).map { Int8(bitPattern: $0) }
        let saltBytes = [UInt8](salt)
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            passwordBytes, passwordBytes.count,
            saltBytes, saltBytes.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            UInt32(iterations),
            &derived, derived.count
        )
        precondition(Int(status) == kCCSuccess, "PBKDF2 derivation failed (status \(status))")
        // SymmetricKey copies the bytes and zeroizes its own storage on release; take the key first, then
        // scrub the intermediate raw-key and password buffers so the derived key material and the password
        // bytes don't linger in freed heap memory (SEC-070). `withUnsafeMutableBytes` + `memset_s` can't be
        // dead-code-eliminated, unlike a plain loop the optimizer may drop.
        let key = SymmetricKey(data: Data(derived))
        derived.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, Int32(0), $0.count) }
        passwordBytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, Int32(0), $0.count) }
        return key
    }

    /// SEC-27: size-agnostic cryptographically-random bytes via CryptoKit's secure RNG. Previously this
    /// hard-`precondition`ed `count == 16` and would `fatalError`/trap if `saltByteCount` were ever changed
    /// — a latent foot-gun. It now serves any positive length by concatenating 256-bit secure draws and
    /// trimming, and fails gracefully (`throw`) on a non-positive count rather than crashing.
    private static func randomBytes(_ count: Int) throws -> Data {
        guard count > 0 else { throw BackupError.encryptionFailed }
        var out = Data()
        out.reserveCapacity(count)
        while out.count < count {
            SymmetricKey(size: .bits256).withUnsafeBytes { out.append(contentsOf: $0) }
        }
        return out.prefix(count)
    }
}

// MARK: - Backup encryption key (SEC-08 / D2 · SEC-061/SEC-062 — default-on via transparent Keychain key)

/// Holds the random data key used by auto-backup encryption. Encryption is now ON BY DEFAULT
/// (SEC-062): whenever a `BackupKeyProviding` is wired the auto-backup bundle is encrypted. The key is
/// generated once and stored in the Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` so it is:
///   • transparent (the user never types a password for an automatic backup),
///   • device-local (`ThisDeviceOnly` ⇒ excluded from device/iCloud backups, never migrates), and
///   • only readable while the device is unlocked.
///
/// With encryption on and a key provider wired, the CSV bundle is wrapped via the SAME
/// `EncryptedExportCoder` envelope used by manual encrypted exports — the key bytes are simply fed as the
/// password. Plaintext CSV is only written when encryption is explicitly disabled or no key provider is
/// wired (e.g. a restore-only construction, which never calls `backUp`). Restore auto-detects the form
/// from the bytes, so a legacy plaintext backup still opens.
public protocol BackupKeyProviding: Sendable {
    /// The stable passphrase for backup encryption, creating+persisting one on first use. The same
    /// value is returned on every call so an encrypted backup can be restored later on this device.
    func passphrase() throws -> String

    /// SEC-057 compatibility: the PRE-SPLIT passphrase for opening a backup written before the
    /// storage/signing key-derivation split, or `nil` when there is no legacy form to fall back to.
    /// `decodeAnyBackup` tries `passphrase()` first and only falls back to this when that fails, so a
    /// backup written by a build that keyed off the raw root key still restores after the split.
    func legacyPassphrase() throws -> String?
}

public extension BackupKeyProviding {
    /// Default: no legacy fallback (a provider with a single, stable passphrase and no history to bridge).
    func legacyPassphrase() throws -> String? { nil }
}

public struct KeychainBackupKeyStore: BackupKeyProviding {
    private let service: String
    private let account: String

    public init(service: String = "net.albayyan.ghawazi.backup", account: String = "auto-backup-key") {
        self.service = service
        self.account = account
    }

    /// D-08 — the NEW iCloud-Keychain-synchronizable item. So a backup made on this device can be
    /// decrypted after a restore on a DIFFERENT device signed into the same iCloud account (previously
    /// the key was `…ThisDeviceOnly`, so a new-device restore was cryptographically impossible — always
    /// `.wrongPassword`). `kSecAttrAccessibleWhenUnlocked` (NOT `…ThisDeviceOnly`) is the only accessibility
    /// class iCloud Keychain actually syncs.
    private var syncableQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: true
        ]
    }

    /// The ORIGINAL (pre-D-08) device-only item. Read as a fallback so a key generated by an older build
    /// is found and migrated rather than silently regenerated — regenerating would make every encrypted
    /// backup that key ever produced permanently unopenable.
    private var legacyQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            // SH-002: force the modern data-protection keychain (never the legacy file-based one) so the
            // backup encryption key keeps consistent protection semantics.
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: false
        ]
    }

    /// SEC-049: the key is stored as the RAW 32 key bytes, not the utf8 of a base64 String, so the
    /// expanded base64 text of the key never lingers in the Keychain item.
    ///
    /// SEC-057: the passphrase is now the base64 of a DERIVED backup-encryption sub-key (HKDF of the raw
    /// root key under a distinct `info` label), NOT the raw root key directly. This domain-separates
    /// backup encryption from any other use of the same root secret (e.g. sync request signing), so a
    /// leaked backup passphrase can't be turned into the signing key and vice versa. Deterministic, so the
    /// same value returns on every call. Backups written before this split were keyed off the raw-key
    /// base64 — exposed as `legacyPassphrase()` and tried by `decodeAnyBackup` as a fallback — so they
    /// still open. The Keychain item format is unchanged (still the 32 raw root bytes).
    public func passphrase() throws -> String {
        let root = try rootKeyData()
        return GhawaziRootKeyDerivation.subKeyData(root: root, purpose: .backupEncryption).base64EncodedString()
    }

    /// SEC-057: the pre-split passphrase — base64 of the RAW root key, exactly what shipped builds
    /// returned before backup encryption moved to a derived sub-key. Used only as a read-time fallback for
    /// an older encrypted backup; never written for a new one.
    public func legacyPassphrase() throws -> String? {
        try rootKeyData().base64EncodedString()
    }

    /// Discovery is read-only, including on a new device waiting for Keychain synchronization.
    fileprivate func existingKey() throws -> Data {
        for query in [syncableQuery, legacyQuery] {
            if let bytes = try loadData(query: query) {
                guard let key = normalize(bytes) else { throw BackupError.keychainUnavailable }
                return key
            }
        }
        throw BackupError.keychainUnavailable
    }

    private func rootKeyData() throws -> Data {
        if let raw = try loadRawKey() { return raw }
        // First use: generate a high-entropy random 256-bit key and persist the RAW bytes.
        let keyData = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try save(keyData)
        return keyData
    }

    /// SEC-049 / D-08: load the raw 256-bit backup key.
    ///   • Tries the NEW synchronizable item FIRST — so a key that has already synced via iCloud Keychain
    ///     (from this device's own migration below, or one written by a newer build on another of the
    ///     user's devices) is used unchanged, and a new-device restore of an existing encrypted backup
    ///     can succeed.
    ///   • Falls back to the LEGACY device-only item (pre-D-08), migrating it — same bytes, re-saved into
    ///     the synchronizable item — on first use, so THIS device's existing encrypted backups keep
    ///     opening while other devices can now decrypt them too. Best-effort: a failed migration just
    ///     retries on the next call; the legacy item is left in place either way, so this device never
    ///     loses the key even if the migration write fails.
    ///   • Also handles the pre-SEC-049 legacy format (utf8 of a base64 string) on whichever item it's
    ///     found in, recovering the raw 32 bytes so `base64EncodedString()` of them still reproduces the
    ///     exact historical passphrase.
    ///   • Absent everywhere permits creation. Unreadable or malformed items fail closed.
    private func loadRawKey() throws -> Data? {
        if let data = try loadData(query: syncableQuery), let raw = normalize(data) {
            return raw
        }
        guard let legacyData = try loadData(query: legacyQuery), let raw = normalize(legacyData) else {
            return nil
        }
        // D-08: migrate the legacy device-only key into the synchronizable item so it starts riding iCloud
        // Keychain from here on. The legacy item is intentionally left untouched (not deleted) — it costs
        // nothing to keep and guarantees this device never regresses if the migration write fails.
        try? saveSyncable(raw)
        return raw
    }

    /// SEC-049 compatibility: recover the raw 32 bytes whether the item holds the new raw-bytes format or
    /// the pre-SEC-049 utf8-of-base64 format.
    private func normalize(_ data: Data) -> Data? {
        if data.count == 32 { return data }
        guard let base64 = String(data: data, encoding: .utf8),
              let raw = Data(base64Encoded: base64), raw.count == 32 else { return nil }
        return raw
    }

    private func loadData(query: [String: Any]) throws -> Data? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data, normalize(data) != nil else {
            throw BackupError.keychainUnavailable
        }
        return data
    }

    /// D-08: new keys are created directly in the SYNCABLE item, so a fresh install's auto-backup key is
    /// iCloud-Keychain-portable from day one; only a pre-existing legacy item goes through `loadRawKey`'s
    /// migration path above.
    private func save(_ keyData: Data) throws {
        try saveSyncable(keyData)
    }

    private func saveSyncable(_ keyData: Data) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: keyData,
            // D-08: `kSecAttrAccessibleWhenUnlocked` (NOT `…ThisDeviceOnly`) is required for the item to
            // actually sync via iCloud Keychain; it still requires the device to be unlocked to read/write.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlocked
        ]
        var addQuery = syncableQuery
        addQuery.merge(attributes) { _, new in new }
        // A key may have arrived between lookup and creation. Never overwrite it.
        guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
            throw BackupError.keychainUnavailable
        }
    }
}

// MARK: - Destination abstraction

/// Where a backup blob is stored. Abstracted so the service is testable without iCloud and so the
/// same code path serves iCloud, a local fallback, and (later) user-chosen export files.
public protocol BackupDestination: Sendable {
    func write(_ data: Data) async throws
    /// The current backup bytes, or `nil` if none exist yet.
    func read() async throws -> Data?
}

/// A `BackupDestination` backed by a single file at a URL. Reads/writes are wrapped in
/// `NSFileCoordinator` so an iCloud-synced file is accessed safely. Works for both the iCloud
/// ubiquity container and a plain local path (the offline fallback), differing only by URL.
public struct FileBackupDestination: BackupDestination {
    /// The auto-backup artifact is now a human-readable CSV bundle (SEC-08 / D2), so the default name
    /// ends in `.csv`. Restore detects the format from the file CONTENTS, not the extension, so a
    /// legacy `ghawazi-backup.json` file still restores if pointed at — only the default name changed.
    public static let defaultFileName = "ghawazi-backup.csv"

    /// The previous default name; resolvers fall back to it so an existing JSON backup keeps restoring.
    public static let legacyFileName = "ghawazi-backup.json"

    public let url: URL

    private let expectedDigest: String?
    private let compareBeforeWrite: Bool

    public init(url: URL) {
        self.url = url
        self.expectedDigest = nil
        self.compareBeforeWrite = false
    }

    fileprivate init(url: URL, expectedDigest: String?) {
        self.url = url
        self.expectedDigest = expectedDigest
        self.compareBeforeWrite = true
    }

    public func write(_ data: Data) async throws {
        try ensureParentDirectoryExists()
        var coordError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { dst in
            // SEC-08: pin file protection so the at-rest bytes are encrypted by the OS while the device
            // is locked (defense in depth on top of the optional bundle encryption toggle). The local
            // Application Support fallback honors this; the iCloud ubiquity container ignores it harmlessly.
            do {
                if compareBeforeWrite {
                    let previous: String?
                    do { previous = DurabilitySection.digest(try ImportSizeGuard.readBackup(dst)) }
                    catch CocoaError.fileReadNoSuchFile { previous = nil }
                    guard previous == expectedDigest else { throw DurabilityArchiveError.restoreVerificationFailed }
                }
                try Task.checkCancellation()
                try data.write(to: dst, options: [.atomic, .completeFileProtection])
            } catch { writeError = error }
        }
        if let coordError { throw coordError }
        if let writeError { throw writeError }
    }

    public func read() async throws -> Data? {
        // Prefer the configured URL; if it's absent, fall back to a sibling LEGACY `.json` backup so an
        // existing user who backed up before the CSV switch can still restore (SEC-08 / D2).
        var target = url
        if !FileManager.default.fileExists(atPath: target.path) {
            let legacy = url.deletingLastPathComponent()
                .appendingPathComponent(FileBackupDestination.legacyFileName)
            guard legacy != url, FileManager.default.fileExists(atPath: legacy.path) else { return nil }
            target = legacy
        }
        var coordError: NSError?
        var readError: Error?
        var result: Data?
        NSFileCoordinator().coordinate(readingItemAt: target, options: [], error: &coordError) { src in
            do { result = try ImportSizeGuard.readBackup(src) } catch { readError = error }
        }
        if let coordError { throw coordError }
        if let readError { throw readError }
        return result
    }

    private func ensureParentDirectoryExists() throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    // MARK: Resolvers

    /// The backup file inside the iCloud ubiquity container's `Documents` folder, or throws
    /// `.iCloudUnavailable`. Resolving the container can be slow — call off the main thread.
    /// The actual iCloud container entitlement is provisioned at signing time (Stage 11).
    public static func iCloudDocuments(
        containerIdentifier: String? = nil,
        fileName: String = defaultFileName
    ) throws -> FileBackupDestination {
        guard let container = FileManager.default.url(forUbiquityContainerIdentifier: containerIdentifier) else {
            throw BackupError.iCloudUnavailable
        }
        let documents = container.appendingPathComponent("Documents", isDirectory: true)
        return FileBackupDestination(url: documents.appendingPathComponent(fileName))
    }

    /// A local Application Support file, used when iCloud is unavailable so backup still works offline.
    public static func localFallback(fileName: String = defaultFileName) throws -> FileBackupDestination {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        return FileBackupDestination(url: base.appendingPathComponent(fileName))
    }

    /// Prefer iCloud; fall back to a local file when iCloud is unavailable. Never fails just because
    /// the user isn't signed into iCloud — backup remains usable, it simply won't sync until iCloud
    /// returns. (A later microstage can migrate the local file into iCloud when it becomes available.)
    public static func preferringICloud(
        containerIdentifier: String? = nil,
        fileName: String = defaultFileName
    ) throws -> FileBackupDestination {
        if let cloud = try? iCloudDocuments(containerIdentifier: containerIdentifier, fileName: fileName) {
            return cloud
        }
        return try localFallback(fileName: fileName)
    }
}

// MARK: - Restore conflict resolution (SEC-05)

/// Which side wins for a single conflicting row when restoring a backup over a NON-empty store.
///
/// SEC-05: the user decides this per row — there is NO timestamp/auto-winner. The shared models carry
/// no `updatedAt` by design, so "which is newer" is the user's call, not a clock's. An old backup can
/// therefore never silently overwrite a row the user changed more recently on this device.
public enum ConflictResolution: Sendable, Equatable, Hashable {
    /// Keep the row currently in the store; skip the backup's version. The safe default.
    case keepLocal
    /// Overwrite the store row with the backup's version.
    case useBackup
}

/// The entity a `RestoreConflict` belongs to (drives the display label and nothing else).
public enum RestoreEntity: String, Sendable, Equatable {
    case account
    case transaction
}

/// One row that exists in BOTH the backup snapshot and the live store with DIFFERING field content,
/// surfaced so the user can choose which version supersedes. Non-conflicting rows never appear here:
/// pure inserts (id only in the backup) and existing rows whose content is byte-identical apply
/// unconditionally, exactly as a plain `restore()` would.
public struct RestoreConflict: Identifiable, Sendable, Equatable {
    public let id: UUID          // the id shared by the local row and the backup row
    public let entity: RestoreEntity
    /// Short human label for the row (account name / transaction merchant), for the row header.
    public let title: String
    /// One-line description of the version CURRENTLY in the store (what `.keepLocal` preserves).
    public let localSummary: String
    /// One-line description of the version IN THE BACKUP (what `.useBackup` would write).
    public let backupSummary: String

    public init(id: UUID, entity: RestoreEntity, title: String, localSummary: String, backupSummary: String) {
        self.id = id
        self.entity = entity
        self.title = title
        self.localSummary = localSummary
        self.backupSummary = backupSummary
    }
}

/// The result of `planRestore`: the decoded snapshot plus the per-row conflicts the user must resolve.
/// An EMPTY `conflicts` set means the restore is unambiguous (clean install, pure additions, or
/// identical rows) and can be applied one-tap via `restore()`/`apply` with no prompt.
public struct RestorePlan: Sendable {
    public let snapshot: BackupSnapshot
    public let conflicts: [RestoreConflict]
    /// Present only for a format-v2 plan. Keeping the validated archive with the plan prevents the
    /// conflict UI from accidentally degrading a complete/scoped v2 restore into the legacy core-only
    /// upsert path when the user confirms their choices.
    let durabilityArchiveData: Data?

    public init(
        snapshot: BackupSnapshot,
        conflicts: [RestoreConflict],
        durabilityArchiveData: Data? = nil
    ) {
        self.snapshot = snapshot
        self.conflicts = conflicts
        self.durabilityArchiveData = durabilityArchiveData
    }

    /// `true` when the store already holds one or more rows whose content differs from the backup, so
    /// the caller should present the conflict UI instead of applying straight away.
    public var hasConflicts: Bool { !conflicts.isEmpty }
}

// MARK: - Service

/// Orchestrates backup and restore over the local repositories and a `BackupDestination`.
///
/// Stateless and `Sendable` (its dependencies are all `Sendable`), so it can be created on demand.
/// Format-v2 complete/recovery restores replace the declared archive domains transactionally. Legacy
/// v1 account/transaction artifacts retain their historical upsert-by-id behavior for compatibility.
public final class BackupService: Sendable {

    /// SEC-081: hard caps on how many rows one restore may carry, so a crafted file can't exhaust memory
    /// or storage during import. Both are far above any realistic personal ledger (the byte cap in
    /// `ExportCoder.decode` is the first line of defence; these bound the materialized row count).
    static let maxImportAccounts = 10_000
    static let maxImportTransactions = 2_000_000

    private let transactions: any TransactionRepository
    private let accounts: any AccountRepository
    private let destination: any BackupDestination
    /// The production composition root injects its one closed durability registry. A nil value exists
    /// only for source-compatible direct constructions; those lazily bind the same twelve stores using
    /// standard persistence rather than falling back to a core-only v1 writer.
    private let injectedDurabilityRegistry: DurabilityDomainRegistry?
    /// Whether the automatic backup bundle is encrypted at the application layer. ON by default
    /// (SEC-062): when a `keyProvider` is wired the bundle is wrapped via `EncryptedExportCoder` keyed off
    /// the transparent, device-local Keychain backup key. Pass `false` to force a plaintext,
    /// human-readable CSV bundle.
    private let isEncryptionEnabled: Bool
    /// Supplies the transparent encryption passphrase when encryption is on. `nil` ⇒ plaintext only
    /// (restore-only constructions pass no provider and never call `backUp`).
    private let keyProvider: (any BackupKeyProviding)?
    private let afterDurabilityRestore: (@Sendable () async throws -> Void)?
    private let restoreActivity: (@Sendable (Bool) async -> Void)?
    private let syncRecovery: SyncRecovery?

    public init(
        transactions: any TransactionRepository,
        accounts: any AccountRepository,
        destination: any BackupDestination,
        isEncryptionEnabled: Bool = true,
        keyProvider: (any BackupKeyProviding)? = nil,
        durabilityRegistry: DurabilityDomainRegistry? = nil,
        afterDurabilityRestore: (@Sendable () async throws -> Void)? = nil,
        restoreActivity: (@Sendable (Bool) async -> Void)? = nil,
        syncRecovery: SyncRecovery? = nil
    ) {
        self.syncRecovery = syncRecovery
        self.transactions = transactions
        self.accounts = accounts
        self.destination = destination
        self.isEncryptionEnabled = isEncryptionEnabled
        self.keyProvider = keyProvider
        self.injectedDurabilityRegistry = durabilityRegistry
        self.afterDurabilityRestore = afterDurabilityRestore
        self.restoreActivity = restoreActivity
    }

    private func durabilityRegistry() async throws -> DurabilityDomainRegistry {
        if let injectedDurabilityRegistry { return injectedDurabilityRegistry }
        return try await MainActor.run {
            try DurabilityDomainRegistry(
                transactions: transactions,
                accounts: accounts,
                islamicFinance: IslamicFinanceStore(),
                nisabSettings: NisabSettingsStore(),
                goals: GoalStore(),
                recurringItems: RecurringStore(),
                liabilities: LiabilityStore(),
                sharing: SharingStore(),
                recurringEnvelopes: RecurringEnvelopeStore(),
                manualAssets: ManualAssetStore(),
                budgets: BudgetStore(),
                salary: SalaryStore()
            )
        }
    }

    /// Portable imports merge stable IDs. Recovery snapshots retain their explicit replacement semantics.
    private func applyDurabilityData(_ data: Data, using _: DurabilityDomainRegistry,
                                     preferIncomingIDs: Set<UUID> = []) async throws {
        let plan = try await reviewRestore(data)
        try await applyReviewed(plan, preferIDs: preferIncomingIDs)
    }

    private func withReset(_ work: @escaping @Sendable () async throws -> Void) async throws {
        if let syncRecovery {
            try await syncRecovery.withReset { try await DurabilityWriteGate.withRestore(work) }
        } else {
            try await DurabilityWriteGate.withRestore(work)
        }
    }

    // MARK: Backup

    /// Gather the full data set, encode it, and write it to the destination. Returns the snapshot
    /// that was written (handy for showing a "last backed up" timestamp).
    ///
    /// The recovery archive is encrypted by default with the existing AES-GCM envelope.
    /// Plaintext requires explicitly disabling encryption. If the Keychain key is unavailable
    /// (device locked before first unlock) `keyProvider.passphrase()` throws `.keychainUnavailable`, which
    /// propagates so the caller DEFERS the backup — nothing is written, never a silent plaintext fallback.
    @discardableResult
    public func backUp(now: Date = Date()) async throws -> BackupSnapshot {
        // D-12: encryption is ON but no key provider was wired at all — writing plaintext below would
        // silently ship an unencrypted CSV bundle (including raw bank-message text) despite the toggle
        // promising encryption. Fail loudly BEFORE gathering/writing anything, distinct from
        // `.keychainUnavailable` (a provider exists but its Keychain item is temporarily unreadable).
        guard !isEncryptionEnabled || keyProvider != nil else {
            throw BackupError.encryptionNotConfigured
        }
        let generation = try syncRecovery?.generation()
        try checkBackupAdmission(generation)
        let registry = try await durabilityRegistry()
        let archive = try await registry.verifiedSource(createdAt: now)
        let plaintext = try DurabilityArchiveCoder.encode(archive)
        let checked = try await registry.validateArchive(plaintext)
        let snapshot = try self.snapshot(from: checked)
        let artifact: Data
        if isEncryptionEnabled, let keyProvider {
            artifact = try EncryptedExportCoder.verifiedExport(plaintext, password: keyProvider.passphrase())
        } else {
            artifact = plaintext
        }
        try await DurabilityWriteGate.withRestore { [self] in
            try checkBackupAdmission(generation)
            guard try await registry.matchesCurrentState(archive) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
            try checkBackupAdmission(generation)
            try await destination.write(artifact)
            if destination is FileBackupDestination {
                guard try await destination.read() == artifact else { throw DurabilityArchiveError.restoreVerificationFailed }
            }
        }
        return snapshot
    }

    private func checkBackupAdmission(_ generation: UUID?) throws {
        try Task.checkCancellation()
        guard let syncRecovery else { return }
        guard try syncRecovery.generation() == generation,
              !PersistenceController.needsRecoveryRestore(),
              !PersistenceController.isLaunchBlocked(),
              !PersistenceController.isProtectedDataUnavailableAtLaunch(),
              !PersistenceController.isEphemeralFallback,
              !DurabilityRestoreCoordinator.pendingMarkerExists else {
            throw DurabilityArchiveError.restoreRecoveryRequired
        }
    }

    /// Build a snapshot from the current store contents (includes archived accounts so a restore is
    /// a faithful copy). Sorted for deterministic output.
    public func makeSnapshot(now: Date = Date()) async throws -> BackupSnapshot {
        let allAccounts = try await accounts.fetchAll(includeArchived: true)
            .sorted { $0.id.uuidString < $1.id.uuidString }
        let allTransactions = try await transactions.fetchAll()
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
        return BackupSnapshot(accounts: allAccounts, transactions: allTransactions, createdAt: now)
    }

    // MARK: Restore

    /// Read the backup, decode it, and apply it to the local store. Throws `.noBackupFound` when the
    /// destination is empty. Returns the restored snapshot.
    ///
    /// Restore is format-agnostic (SEC-08 / D2): it accepts an encrypted bundle, a plaintext CSV
    /// bundle, OR a legacy plaintext JSON snapshot — auto-detected from the bytes — so a user can
    /// always recover whichever artifact a previous build wrote.
    @discardableResult
    public func restore() async throws -> BackupSnapshot {
        guard let data = try await destination.read() else { throw BackupError.noBackupFound }
        let plaintext = try plaintextArtifact(data)
        if isDurabilityArchive(plaintext) {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(plaintext)
            try await applyDurabilityData(plaintext, using: registry)
            return try snapshot(from: archive)
        }
        let snapshot = try decodePlaintextBackup(plaintext)
        try await apply(snapshot) // Explicit v1 compatibility path retains its legacy upsert semantics.
        return snapshot
    }

    /// D-14 — like `restore()`, but also reports the CSV transaction-row count so a caller can show
    /// "restored N of M" when some rows were dropped as unparsable (best-effort restore never fails
    /// outright on a single bad row). `totalTransactions` is `nil` when the backup wasn't a CSV bundle
    /// (legacy plaintext JSON snapshot), which has no silent per-row drop to report.
    @discardableResult
    public func restoreReporting() async throws -> (snapshot: BackupSnapshot, restoredTransactions: Int, totalTransactions: Int?) {
        guard let data = try await destination.read() else { throw BackupError.noBackupFound }
        let plaintext = try plaintextArtifact(data)
        if isDurabilityArchive(plaintext) {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(plaintext)
            try await applyDurabilityData(plaintext, using: registry)
            let snapshot = try snapshot(from: archive)
            return (snapshot, snapshot.transactions.count, snapshot.transactions.count)
        }
        let (snapshot, total) = try decodePlaintextBackupReporting(plaintext)
        try await apply(snapshot)
        return (snapshot, snapshot.transactions.count, total)
    }

    private func plaintextArtifact(_ data: Data) throws -> Data {
        if looksLikeEncryptedEnvelope(data) {
            guard let keyProvider else { throw BackupError.keychainUnavailable }
            return try decryptEnvelope(data, keyProvider: keyProvider)
        }
        return data
    }

    private func isDurabilityArchive(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["sections"] != nil && object["purpose"] != nil
    }

    private func durabilityArchiveData(from data: Data) -> Data? {
        if isDurabilityArchive(data) { return data }
        return LocalDataExportService.durabilityArchiveData(from: data)
    }

    private func snapshot(from archive: DurabilityArchive) throws -> BackupSnapshot {
        guard let accountSection = archive.sections.first(where: { $0.id == .accounts }),
              let transactionSection = archive.sections.first(where: { $0.id == .transactions }) else {
            throw DurabilityArchiveError.missingRequiredSection(.accounts)
        }
        let accounts = try DurabilityPayloadCoder.decode([Account].self, from: accountSection.payload).value
        let transactions = try DurabilityPayloadCoder.decode([Transaction].self, from: transactionSection.payload).value
        return BackupSnapshot(accounts: accounts, transactions: transactions, createdAt: archive.createdAt)
    }

    private func replacingCoreSections(
        in archive: DurabilityArchive,
        accounts: [Account],
        transactions: [Transaction]
    ) throws -> DurabilityArchive {
        let accountPayload = try DurabilityPayloadCoder.encode(accounts, recordCount: accounts.count)
        let transactionPayload = try DurabilityPayloadCoder.encode(transactions, recordCount: transactions.count)
        var replacedAccounts = false
        var replacedTransactions = false
        let sections = archive.sections.map { section -> DurabilitySection in
            switch section.id {
            case .accounts:
                replacedAccounts = true
                return DurabilitySection(
                    id: .accounts,
                    schemaVersion: section.schemaVersion,
                    payload: accountPayload,
                    recordCount: accounts.count
                )
            case .transactions:
                replacedTransactions = true
                return DurabilitySection(
                    id: .transactions,
                    schemaVersion: section.schemaVersion,
                    payload: transactionPayload,
                    recordCount: transactions.count
                )
            default:
                return section
            }
        }
        guard replacedAccounts else { throw DurabilityArchiveError.missingRequiredSection(.accounts) }
        guard replacedTransactions else { throw DurabilityArchiveError.missingRequiredSection(.transactions) }
        return DurabilityArchive(
            formatVersion: archive.formatVersion,
            createdAt: archive.createdAt,
            purpose: archive.purpose,
            sections: sections
        )
    }

    /// D-14 — localized "restored N of M" copy for whichever restore UI surfaces `restoreReporting()`'s
    /// (or `importAnyFile`'s) counts. Only meaningful when `total > restored`; callers should not show
    /// this line when the counts are equal (or `total` is `nil`).
    public static func partialRestoreMessage(restored: Int, total: Int) -> String {
        String(localized: "backup.restore.partialCount",
               defaultValue: "Restored \(restored) of \(total) transactions.")
    }

    /// Decode any supported backup artifact into a snapshot, in priority order:
    ///   1. Encrypted bundle (envelope) → decrypt with the Keychain key, then CSV-or-JSON within.
    ///   2. Plaintext CSV bundle (the current default).
    ///   3. Legacy plaintext JSON snapshot (`BackupCoder`).
    func decodeAnyBackup(_ data: Data) throws -> BackupSnapshot {
        // 1. Encrypted (only if a key provider is configured to derive the same key).
        if looksLikeEncryptedEnvelope(data) {
            guard let keyProvider else { throw BackupError.keychainUnavailable }
            let plaintext = try decryptEnvelope(data, keyProvider: keyProvider)
            return try decodePlaintextBackup(plaintext)
        }
        return try decodePlaintextBackup(data)
    }

    /// SEC-057: decrypt an encrypted envelope, trying the current DERIVED passphrase first and falling
    /// back ONCE to the provider's `legacyPassphrase()` (base64 of the raw root key) when that fails with a
    /// wrong-password authentication error. This is the compatibility path for a backup written before the
    /// storage/signing key-derivation split: such a file was keyed off the raw root key, so the derived
    /// passphrase can't open it, but the legacy one still can. A genuinely wrong key/tampered file fails
    /// both and surfaces `.wrongPassword` unchanged; other errors (decode/format) propagate as before.
    private func decryptEnvelope(_ data: Data, keyProvider: any BackupKeyProviding) throws -> Data {
        if let store = keyProvider as? KeychainBackupKeyStore {
            let root = try store.existingKey()
            let password = GhawaziRootKeyDerivation.subKeyData(root: root, purpose: .backupEncryption).base64EncodedString()
            do { return try EncryptedExportCoder.decrypt(data, password: password) }
            catch BackupError.wrongPassword {
                return try EncryptedExportCoder.decrypt(data, password: root.base64EncodedString())
            }
        }
        do {
            return try EncryptedExportCoder.decrypt(data, password: keyProvider.passphrase())
        } catch BackupError.wrongPassword {
            guard let legacy = try keyProvider.legacyPassphrase() else { throw BackupError.wrongPassword }
            return try EncryptedExportCoder.decrypt(data, password: legacy)
        }
    }

    /// Decode an UNENCRYPTED artifact: CSV bundle first, then legacy JSON snapshot.
    private func decodePlaintextBackup(_ data: Data) throws -> BackupSnapshot {
        if CSVBackupBundle.isCSVBundle(data) {
            return try CSVBackupBundle.decode(data)
        }
        return try BackupCoder.decode(data)
    }

    /// D-14: reporting twin of `decodeAnyBackup` — same priority order, but threads the CSV row-count
    /// report through instead of discarding it.
    private func decodeAnyBackupReporting(_ data: Data) throws -> (snapshot: BackupSnapshot, transactionsTotal: Int?) {
        if looksLikeEncryptedEnvelope(data) {
            guard let keyProvider else { throw BackupError.keychainUnavailable }
            let plaintext = try decryptEnvelope(data, keyProvider: keyProvider)
            return try decodePlaintextBackupReporting(plaintext)
        }
        return try decodePlaintextBackupReporting(data)
    }

    /// D-14: reporting twin of `decodePlaintextBackup`.
    private func decodePlaintextBackupReporting(_ data: Data) throws -> (snapshot: BackupSnapshot, transactionsTotal: Int?) {
        if CSVBackupBundle.isCSVBundle(data) {
            let (snapshot, _, transactionsTotal) = try CSVBackupBundle.decodeReporting(data)
            return (snapshot, transactionsTotal)
        }
        // A legacy plaintext JSON snapshot decodes via `Codable` directly — no per-row drop to report.
        return (try BackupCoder.decode(data), nil)
    }

    /// Cheap structural sniff for the encrypted envelope JSON (avoids a full decode just to classify).
    private func looksLikeEncryptedEnvelope(_ data: Data) -> Bool {
        guard !CSVBackupBundle.isCSVBundle(data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["kdf"] != nil && object["combined"] != nil && object["salt"] != nil
    }

    /// Upsert every account and transaction from `snapshot` into the local store. Accounts first so
    /// transactions reference existing account containers. Existing rows are updated in place; missing
    /// rows are inserted — so on a clean install this reproduces the backed-up data set exactly.
    ///
    /// PERF-26: existence is decided with a SINGLE bulk read per entity (`fetchAll`) instead of one
    /// `fetch(id:)` round-trip per row, eliminating the N existence queries of a large restore. The
    /// per-row `insert`/`update` is still the protocol surface available here; a future repository-level
    /// bulk upsert can collapse the writes further without changing this orchestration.
    ///
    /// Note: `update` is retention-controlled and will not resurrect a `rawMessage` purged on this
    /// device. A clean-install restore goes through `insert`, which does carry `rawMessage`.
    public func apply(_ snapshot: BackupSnapshot) async throws {
        // SEC-081: cap the row counts a single restore may carry BEFORE any store read/write, so a crafted
        // file can't exhaust memory/storage. Rejected as a whole; the live store is untouched.
        guard snapshot.accounts.count <= Self.maxImportAccounts,
              snapshot.transactions.count <= Self.maxImportTransactions else {
            throw BackupError.importTooLarge
        }
        let existingAccountIds = Set(try await accounts.fetchAll(includeArchived: true).map(\.id))
        // SEC-079/080: validate referential integrity BEFORE any write, so a malformed/malicious snapshot
        // is rejected as a whole rather than half-applied (leaving orphan transactions). Every imported
        // transaction must reference an account that is in this snapshot or already in the store. The
        // reads above have not mutated anything yet, so throwing here leaves the live store untouched.
        let knownAccountIds = existingAccountIds.union(snapshot.accounts.map(\.id))
        for transaction in snapshot.transactions where !knownAccountIds.contains(transaction.accountId) {
            throw BackupError.referentialIntegrity
        }
        for account in snapshot.accounts {
            if existingAccountIds.contains(account.id) {
                try await accounts.update(account)
            } else {
                try await accounts.insert(account)
            }
        }

        // SEC-083: re-validate the `linkedTransferId` foreign key on import. A crafted file could point a
        // transaction's transfer link at an id that exists on neither side, or (for a shared export) at
        // another user's transaction. Any link that doesn't resolve to a transaction in this same snapshot
        // is stripped to nil so the restore can't create a dangling or cross-user link. (Links WITHIN the
        // snapshot are preserved, so a legitimate transfer pair round-trips.)
        let snapshotTransactionIds = Set(snapshot.transactions.map(\.id))
        let existingTransactionIds = Set(try await transactions.fetchAll().map(\.id))
        // PERF-001: partition into inserts vs updates preserving the EXACT per-row decision above, then
        // collapse to batched store writes (one SQLite save each) when the store supports them. The
        // insert branch still carries rawMessage with purge-preservation; the update branch still uses
        // dto.update(from:) which never touches rawMessage — semantics identical to the per-row path.
        var toInsert: [Transaction] = []
        var toUpdate: [Transaction] = []
        for var transaction in snapshot.transactions {
            if let link = transaction.linkedTransferId,
               !snapshotTransactionIds.contains(link),
               !existingTransactionIds.contains(link) {
                transaction.linkedTransferId = nil
            }
            if existingTransactionIds.contains(transaction.id) {
                toUpdate.append(transaction)
            } else {
                toInsert.append(transaction)
            }
        }
        try await batchWriteTransactions(insert: toInsert, update: toUpdate)
    }

    /// PERF-001: batched restore writes. Uses the existing `BatchInserting`/`BatchUpdating` opt-in
    /// conformances (TransactionStore) for one save per batch; falls back to per-row for stores (in-memory
    /// fakes, decoy) that don't conform, so behavior is unchanged for them.
    private func batchWriteTransactions(insert toInsert: [Transaction], update toUpdate: [Transaction]) async throws {
        if !toInsert.isEmpty {
            if let batch = transactions as? any BatchInsertingTransactionRepository {
                try await batch.insert(toInsert)
            } else {
                for t in toInsert { try await transactions.insert(t) }
            }
        }
        if !toUpdate.isEmpty {
            if let batch = transactions as? any BatchUpdatingTransactionRepository {
                try await batch.update(toUpdate)
            } else {
                for t in toUpdate { try await transactions.update(t) }
            }
        }
    }

    // MARK: Restore with per-conflict user choice (SEC-05)

    /// SEC-05: read the backup and produce a `RestorePlan` — the decoded snapshot plus the set of rows
    /// that exist in BOTH the backup and the live store with DIFFERING content — WITHOUT writing anything.
    /// A caller inspects `plan.hasConflicts`: an empty set means restore is unambiguous and can go straight
    /// through `apply` (one-tap), while a non-empty set should be surfaced to the user via
    /// `BackupRestoreConflictView` so they choose which version wins per row, then resolved with
    /// `applyResolved(_:decisions:)`. Mirrors `restore()`'s format-agnostic decode path.
    public func planRestore() async throws -> RestorePlan {
        guard let data = try await destination.read() else { throw BackupError.noBackupFound }
        let plaintext = try plaintextArtifact(data)
        if let archiveData = durabilityArchiveData(from: plaintext) {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(archiveData)
            let base = try await planRestore(snapshot(from: archive))
            return RestorePlan(
                snapshot: base.snapshot,
                conflicts: base.conflicts,
                durabilityArchiveData: archiveData
            )
        }
        let snapshot = try decodePlaintextBackup(plaintext)
        return try await planRestore(snapshot)
    }

    /// SEC-05: build the conflict plan for an already-decoded snapshot. Read-only — no store mutation, so a
    /// caller can present the choice UI before committing. A row is a conflict only when the same id is
    /// present in the store AND the backup with content that differs (`!=`); pure inserts (id only in the
    /// backup) and byte-identical rows are NOT conflicts and apply unconditionally in `applyResolved`.
    public func planRestore(_ snapshot: BackupSnapshot) async throws -> RestorePlan {
        // SEC-081: apply the same row-count cap here (before any store read) as `apply`, so planning a
        // crafted oversized file is rejected up front rather than materializing its rows.
        guard snapshot.accounts.count <= Self.maxImportAccounts,
              snapshot.transactions.count <= Self.maxImportTransactions else {
            throw BackupError.importTooLarge
        }
        let liveAccounts = try await accounts.fetchAll(includeArchived: true)
        let liveTransactions = try await transactions.fetchAll()
        return Self.corePlan(snapshot, liveAccounts: liveAccounts, liveTransactions: liveTransactions)
    }

    private static func corePlan(_ snapshot: BackupSnapshot, liveAccounts: [Account],
                                 liveTransactions: [Transaction]) -> RestorePlan {
        let liveAccountById = Dictionary(liveAccounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let liveTxById = Dictionary(liveTransactions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var conflicts: [RestoreConflict] = []
        for account in snapshot.accounts {
            guard let local = liveAccountById[account.id], local != account else { continue }
            conflicts.append(RestoreConflict(
                id: account.id,
                entity: .account,
                title: account.name.isEmpty ? local.name : account.name,
                localSummary: Self.accountSummary(local),
                backupSummary: Self.accountSummary(account)
            ))
        }
        for transaction in snapshot.transactions {
            guard let local = liveTxById[transaction.id], local != transaction else { continue }
            conflicts.append(RestoreConflict(
                id: transaction.id,
                entity: .transaction,
                title: transaction.merchantName ?? local.merchantName ?? transaction.amount.displayString(),
                localSummary: Self.transactionSummary(local),
                backupSummary: Self.transactionSummary(transaction)
            ))
        }
        return RestorePlan(snapshot: snapshot, conflicts: conflicts)
    }

    /// SEC-05: apply a planned restore honoring the user's per-conflict decision. `.keepLocal` (the safe
    /// default for any conflict id absent from `decisions`) SKIPS the update so the live row survives;
    /// `.useBackup` performs the update so the backup row wins. Non-conflicting inserts and updates apply
    /// exactly as `apply` does. There is NO timestamp/auto-winner — recency is the user's call (SEC-05).
    ///
    /// The SEC-079/080/081/083 validations are unchanged and still run BEFORE any write, so a
    /// malformed/malicious snapshot is rejected as a whole and the live store is left untouched.
    public func applyResolved(_ plan: RestorePlan, decisions: [UUID: ConflictResolution]) async throws {
        let snapshot = plan.snapshot
        // SEC-081: cap the row counts BEFORE any store read/write (identical to `apply`).
        guard snapshot.accounts.count <= Self.maxImportAccounts,
              snapshot.transactions.count <= Self.maxImportTransactions else {
            throw BackupError.importTooLarge
        }
        let existingAccountIds = Set(try await accounts.fetchAll(includeArchived: true).map(\.id))
        // SEC-079/080: referential integrity BEFORE any write — every imported transaction must reference an
        // account in this snapshot or already in the store; otherwise reject the whole restore untouched.
        let knownAccountIds = existingAccountIds.union(snapshot.accounts.map(\.id))
        for transaction in snapshot.transactions where !knownAccountIds.contains(transaction.accountId) {
            throw BackupError.referentialIntegrity
        }

        // SEC-05: the ids the user was asked to resolve. A conflict resolved as `.keepLocal` (or left at the
        // default) skips its `update`; everything else upserts as usual.
        let conflictIds = Set(plan.conflicts.map(\.id))
        func keepsLocal(_ id: UUID) -> Bool {
            conflictIds.contains(id) && decisions[id, default: .keepLocal] == .keepLocal
        }

        if let archiveData = plan.durabilityArchiveData {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(archiveData)
            let liveAccounts = try await accounts.fetchAll(includeArchived: true)
            let liveTransactions = try await transactions.fetchAll()
            let liveAccountByID = Dictionary(
                liveAccounts.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let liveTransactionByID = Dictionary(
                liveTransactions.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let resolvedAccounts = snapshot.accounts.map { account in
                keepsLocal(account.id) ? (liveAccountByID[account.id] ?? account) : account
            }
            let resolvedTransactions = snapshot.transactions.map { transaction in
                keepsLocal(transaction.id) ? (liveTransactionByID[transaction.id] ?? transaction) : transaction
            }
            let resolvedArchive = try replacingCoreSections(
                in: archive,
                accounts: resolvedAccounts,
                transactions: resolvedTransactions
            )
            try await applyDurabilityData(DurabilityArchiveCoder.encode(resolvedArchive), using: registry,
                                         preferIncomingIDs: Set(decisions.filter { $0.value == .useBackup }.keys))
            return
        }

        for account in snapshot.accounts {
            if existingAccountIds.contains(account.id) {
                if keepsLocal(account.id) { continue }   // SEC-05: user chose to keep the live account row
                try await accounts.update(account)
            } else {
                try await accounts.insert(account)
            }
        }

        // SEC-083: re-validate `linkedTransferId` on import (identical to `apply`) — a link that resolves to
        // no transaction in this snapshot or the store is stripped so the restore can't create a dangling or
        // cross-user transfer link.
        let snapshotTransactionIds = Set(snapshot.transactions.map(\.id))
        let existingTransactionIds = Set(try await transactions.fetchAll().map(\.id))
        // PERF-001: same insert/update partition + batched write as `apply`, but rows the user chose to
        // keep local (SEC-05) are excluded from the batch entirely — matching the per-row `continue`.
        var toInsert: [Transaction] = []
        var toUpdate: [Transaction] = []
        for var transaction in snapshot.transactions {
            if let link = transaction.linkedTransferId,
               !snapshotTransactionIds.contains(link),
               !existingTransactionIds.contains(link) {
                transaction.linkedTransferId = nil
            }
            if existingTransactionIds.contains(transaction.id) {
                if keepsLocal(transaction.id) { continue }   // SEC-05: user chose to keep the live row
                toUpdate.append(transaction)
            } else {
                toInsert.append(transaction)
            }
        }
        try await batchWriteTransactions(insert: toInsert, update: toUpdate)
    }

    /// SEC-05: one-line, language-neutral description of an account row for the conflict list (name + bank).
    static func accountSummary(_ account: Account) -> String {
        let parts = [account.name, account.bankName ?? ""].filter { !$0.isEmpty }
        return parts.isEmpty ? account.name : parts.joined(separator: " · ")
    }

    /// SEC-05: one-line, language-neutral description of a transaction row for the conflict list
    /// (amount + merchant). Uses `Money.displayString` so the amount honors the account's currency scale.
    static func transactionSummary(_ transaction: Transaction) -> String {
        let amount = transaction.amount.displayString()
        if let merchant = transaction.merchantName, !merchant.isEmpty {
            return "\(amount) · \(merchant)"
        }
        return amount
    }

    // MARK: Export / import (v0.8.5 — portable file)

    /// Build a portable `ExportBundle` (cross-platform wire shape) from the full data set. Reuses the
    /// same gathering/sorting as iCloud backup, then maps domain → wire records.
    public func makeExportBundle(now: Date = Date()) async throws -> ExportBundle {
        let snapshot = try await makeSnapshot(now: now)
        return ExportBundle(
            accounts: snapshot.accounts.map { AccountWire($0) },
            transactions: snapshot.transactions.map { TransactionWire($0) },
            exportedAt: SyncDate.string(now)
        )
    }

    /// The bytes of a portable export. The caller writes them wherever the user chooses (Files app /
    /// share sheet via SwiftUI `.fileExporter`).
    public func exportData(now: Date = Date()) async throws -> Data {
        let registry = try await durabilityRegistry()
        let source = try await registry.verifiedSource(createdAt: now)
        let archive = DurabilityArchive(createdAt: now, purpose: .completePortableArchive, sections: source.sections)
        // Preserve the existing portable-export privacy boundary: raw source messages belong in the
        // encrypted local/recovery artifact, not in the cross-platform file export.
        let data = try DurabilityArchiveCoder.encode(redactingRawMessages(in: archive))
        try await registry.validateArchive(data)
        return data
    }

    /// Convenience: write the export bundle to a file URL atomically.
    public func export(to url: URL, now: Date = Date()) async throws {
        let data = try await exportData(now: now)
        try data.write(to: url, options: .atomic)
    }

    /// Decode a portable export bundle and apply it to the local store (upsert by id). Returns the bundle.
    @discardableResult
    public func importData(_ data: Data) async throws -> ExportBundle {
        if let archiveData = durabilityArchiveData(from: data) {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(archiveData)
            try await applyDurabilityData(archiveData, using: registry)
            return try exportBundle(from: archive)
        }
        // Explicit legacy-v1 compatibility: old server/device exports remain readable and retain their
        // historical core-only upsert semantics. They are never labeled or promoted as v2 complete.
        let bundle = try ExportCoder.decode(data)
        try await apply(bundle)
        return bundle
    }

    /// Read a user-provided export file (handling security-scoped access from the document picker) and
    /// import it. Throws `.noBackupFound` if the file is missing/unreadable.
    @discardableResult
    public func importFile(at url: URL) async throws -> ExportBundle {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Self.readImportFile(at: url)
        return try await importData(data)
    }

    /// D-04 — like `importFile`, but returns the CONFLICT PLAN instead of applying immediately, so a
    /// restore-from-file UI can present `BackupRestoreConflictView` exactly as the iCloud restore path
    /// does instead of always silently overwriting newer local edits. `importFile` above is UNCHANGED
    /// (still applies unconditionally) — this is an additive alternative for callers that want to check
    /// `plan.hasConflicts` first. The zero-conflict case can be applied one-tap via
    /// `service.applyResolved(plan, decisions: [:])` (every conflict defaults to `.keepLocal`, and there
    /// are none) or `service.apply(plan.snapshot)` directly.
    public func importFilePlanned(at url: URL) async throws -> RestorePlan {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Self.readImportFile(at: url)
        let snapshot: BackupSnapshot
        if let archiveData = durabilityArchiveData(from: data) {
            let registry = try await durabilityRegistry()
            let archive = try await registry.validateArchive(archiveData)
            snapshot = try self.snapshot(from: archive)
            let base = try await planRestore(snapshot)
            return RestorePlan(
                snapshot: base.snapshot,
                conflicts: base.conflicts,
                durabilityArchiveData: archiveData
            )
        } else {
            let bundle = try ExportCoder.decode(data)
            snapshot = BackupSnapshot(
                accounts: bundle.accounts.compactMap { $0.toAccount() },
                transactions: bundle.transactions.compactMap { $0.toTransaction() }
            )
        }
        return try await planRestore(snapshot)
    }

    /// Apply a portable bundle: map wire → domain (dropping any unparsable record) and upsert via the
    /// snapshot path, so accounts land before transactions and a fresh install reproduces the data set.
    public func apply(_ bundle: ExportBundle) async throws {
        // Direct callers can bypass ExportCoder.decode; do not compactMap unsupported statuses out.
        guard bundle.transactions.allSatisfy({ $0.resolvedSettlementStatus != nil }) else {
            throw BackupError.unsupportedTransactionStatus
        }
        try await apply(BackupSnapshot(
            accounts: bundle.accounts.compactMap { $0.toAccount() },
            transactions: bundle.transactions.compactMap { $0.toTransaction() }
        ))
    }

    // MARK: Encrypted export / import (v0.10.3 — password-protected file)

    /// The bytes of a **password-encrypted** export. Same `ExportBundle` content as `exportData`, but
    /// wrapped in an AES-GCM envelope keyed off `password`. The caller writes them wherever the user
    /// chooses; the file cannot be read without the password.
    public func exportEncryptedData(password: String, now: Date = Date()) async throws -> Data {
        let plaintext = try await exportData(now: now)
        return try EncryptedExportCoder.verifiedExport(plaintext, password: password)
    }

    /// Convenience: write an encrypted export to a file URL atomically.
    public func exportEncrypted(to url: URL, password: String, now: Date = Date()) async throws {
        let data = try await exportEncryptedData(password: password, now: now)
        try data.write(to: url, options: .atomic)
    }

    /// Decrypt a password-encrypted export and import it (upsert by id). Throws `.wrongPassword` when
    /// the password is wrong. Returns the decrypted bundle.
    @discardableResult
    public func importEncryptedData(_ data: Data, password: String) async throws -> ExportBundle {
        let plaintext = try EncryptedExportCoder.decrypt(data, password: password)
        return try await importData(plaintext)
    }

    /// Read a user-provided encrypted export file (handling security-scoped access from the document
    /// picker), decrypt it with `password`, and import it. Throws `.noBackupFound` if unreadable.
    @discardableResult
    public func importEncryptedFile(at url: URL, password: String) async throws -> ExportBundle {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Self.readImportFile(at: url)
        return try await importEncryptedData(data, password: password)
    }

    // MARK: Verify (SEC-076 — validate integrity without importing)

    /// SEC-076: open and validate a password-encrypted export WITHOUT touching the store, so the user can
    /// confirm a backup is intact and the password is correct before they rely on it. Runs the full
    /// integrity chain — envelope decode, AES-GCM authentication (`.wrongPassword` on a bad password or
    /// tampered file), and `ExportBundle` decode — then returns the decoded bundle. Nothing is written.
    @discardableResult
    public func verifyEncryptedData(_ data: Data, password: String) throws -> ExportBundle {
        let plaintext = try EncryptedExportCoder.decrypt(data, password: password)
        if let archiveData = durabilityArchiveData(from: plaintext) {
            let archive = try DurabilityArchiveCoder.decode(archiveData)
            try validatePortableArchiveStructure(archive)
            return try exportBundle(from: archive)
        }
        return try ExportCoder.decode(plaintext)
    }

    /// SEC-076: read a user-picked encrypted export file and verify it (see `verifyEncryptedData`) without
    /// importing. Handles security-scoped access; throws `.noBackupFound` when the file is unreadable.
    @discardableResult
    public func verifyEncryptedFile(at url: URL, password: String) throws -> ExportBundle {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Self.readImportFile(at: url)
        return try verifyEncryptedData(data, password: password)
    }

    // MARK: Any-format import (D-03 — sniff encrypted vs. plaintext, teach every artifact this app writes)

    /// Programmatic counterpart of the chooser. Normalize legacy, protected and v2 files
    /// through the same review and apply policy, retaining local conflicts by default.
    @discardableResult
    public func importAnyFile(
        at url: URL, passphrase: String
    ) async throws -> (snapshot: BackupSnapshot, restoredTransactions: Int, totalTransactions: Int?) {
        let data = try await readPickedBackup(url)
        let plan = try await reviewRestore(data, password: passphrase)
        let archive = try DurabilityArchiveCoder.decode(plan.bytes)
        let snapshot = try self.snapshot(from: archive)
        try await applyReviewed(plan)
        let rejected = plan.domains.first { $0.id == .transactions }?.rejected ?? 0
        return (snapshot, snapshot.transactions.count, snapshot.transactions.count + rejected)
    }

    private func redactingRawMessages(in archive: DurabilityArchive) throws -> DurabilityArchive {
        var sections = archive.sections
        guard let index = sections.firstIndex(where: { $0.id == .transactions }) else { return archive }
        let envelope = try DurabilityPayloadCoder.decode([Transaction].self, from: sections[index].payload)
        let redacted = envelope.value.map { transaction -> Transaction in
            var copy = transaction
            copy.rawMessage = nil
            return copy
        }
        let payload = try DurabilityPayloadCoder.encode(redacted, recordCount: redacted.count)
        sections[index] = DurabilitySection(
            id: .transactions,
            schemaVersion: sections[index].schemaVersion,
            payload: payload,
            recordCount: redacted.count
        )
        return DurabilityArchive(
            formatVersion: archive.formatVersion,
            createdAt: archive.createdAt,
            purpose: archive.purpose,
            sections: sections
        )
    }

    private func exportBundle(from archive: DurabilityArchive) throws -> ExportBundle {
        let snapshot = try snapshot(from: archive)
        return ExportBundle(
            accounts: snapshot.accounts.map(AccountWire.init),
            transactions: snapshot.transactions.map(TransactionWire.init),
            exportedAt: SyncDate.string(archive.createdAt)
        )
    }

    /// Synchronous integrity check used by the existing synchronous verify API. Import/restore performs
    /// the stronger adapter validation and relationship planning before any write.
    private func validatePortableArchiveStructure(_ archive: DurabilityArchive) throws {
        guard archive.formatVersion == DurabilityArchive.currentFormatVersion else {
            throw DurabilityArchiveError.unsupportedArchiveVersion(archive.formatVersion)
        }
        let required = DurabilityArchive.requiredDomains(for: archive.purpose)
        let allowed = DurabilityArchive.allowedDomains(for: archive.purpose)
        var seen = Set<DurabilityDomainID>()
        for section in archive.sections {
            guard seen.insert(section.id).inserted else {
                throw DurabilityArchiveError.duplicateSection(section.id)
            }
            guard allowed.contains(section.id) else {
                throw DurabilityArchiveError.purposeIncompatibleSection(section.id, archive.purpose)
            }
            guard section.schemaVersion == 1 else {
                throw DurabilityArchiveError.unsupportedSectionVersion(section.id, section.schemaVersion)
            }
            guard DurabilitySection.digest(section.payload) == section.sha256 else {
                throw DurabilityArchiveError.checksumMismatch(section.id)
            }
            guard try DurabilityPayloadCoder.embeddedRecordCount(in: section.payload) == section.recordCount else {
                throw DurabilityArchiveError.recordCountMismatch(section.id)
            }
        }
        for id in DurabilityDomainID.allCases where required.contains(id) && !seen.contains(id) {
            throw DurabilityArchiveError.missingRequiredSection(id)
        }
    }

    /// SEC-29: read a user-picked import file with fidelity. Only a genuinely absent file maps to
    /// `.noBackupFound`; every other read failure (permission denied, iCloud placeholder not downloaded,
    /// disk/corruption error) is propagated as its underlying `CocoaError`, so the UI can surface an
    /// actionable message instead of the misleading "no backup found".
    private static func readImportFile(at url: URL) throws -> Data {
        do {
            return try ImportSizeGuard.readBackup(url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            throw BackupError.noBackupFound
        }
    }
}

// MARK: - Shared read-only restore review

struct RestoreDomainReview: Identifiable, Equatable, Sendable {
    let id: DurabilityDomainID
    let incoming: Int?
    let additions: Int
    let conflicts: Int
    let removals: Int
    let rejected: Int
    let compound: Bool
}

struct ReviewedRestore: Sendable {
    let rowConflicts: [RestoreConflict]
    let domains: [RestoreDomainReview]
    let purpose: DurabilityArchivePurpose
    let createdAt: Date
    fileprivate let bytes: Data
    fileprivate let reviewedRevision: [String]
    fileprivate let generation: UUID?
}

extension BackupService {
    func readPickedBackup(_ url: URL) async throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try Self.readImportFile(at: url)
    }

    private func inspectedArchive(_ bytes: Data, password: String?)
        async throws -> (Data, [DurabilityDomainID: Int]) {
        guard bytes.count <= ImportSizeGuard.maxEncodedBytes else { throw BackupError.importTooLarge }
        let data: Data
        if let password, !password.isEmpty, looksLikeEncryptedEnvelope(bytes) {
            data = try EncryptedExportCoder.decrypt(bytes, password: password)
        } else {
            data = try plaintextArtifact(bytes)
        }
        guard data.count <= ImportSizeGuard.maxDecodedBytes else { throw BackupError.importTooLarge }
        if let archive = durabilityArchiveData(from: data) {
            return (archive, [:])
        }

        // Normalize only the legacy two-domain formats. Never collapse a v2 file into a snapshot.
        let source: BackupSnapshot
        var rejects: [DurabilityDomainID: Int] = [:]
        if CSVBackupBundle.isCSVBundle(data) {
            let report = try CSVBackupBundle.decodeReporting(data)
            source = report.snapshot
            rejects[.accounts] = report.accountsTotal - source.accounts.count
            rejects[.transactions] = report.transactionsTotal - source.transactions.count
        } else if let header = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  header["exportedAt"] != nil {
            let bundle = try ExportCoder.decode(data)
            source = BackupSnapshot(accounts: bundle.accounts.compactMap { $0.toAccount() },
                                    transactions: bundle.transactions.compactMap { $0.toTransaction() })
            rejects[.accounts] = bundle.accounts.count - source.accounts.count
            rejects[.transactions] = bundle.transactions.count - source.transactions.count
        } else {
            source = try BackupCoder.decode(data)
        }
        let archive = try DurabilityArchive.core(accounts: source.accounts, transactions: source.transactions,
                                                 createdAt: source.createdAt)
        return (try DurabilityArchiveCoder.encode(archive), rejects)
    }

    func reviewRestore(_ bytes: Data, password: String? = nil) async throws -> ReviewedRestore {
        try Task.checkCancellation()
        if syncRecovery != nil, PersistenceController.isEphemeralFallback {
            throw DurabilityArchiveError.restoreRecoveryRequired
        }
        let generation = try syncRecovery?.generation()
        let registry = try await durabilityRegistry()
        let (data, rejects) = try await inspectedArchive(bytes, password: password)
        let incoming = try await registry.validateArchive(data)
        let local = try await registry.verifiedSource(forRestore: true)
        let domains = try local.sections.map { section -> RestoreDomainReview in
            try Task.checkCancellation()
            let remote = incoming.sections.first { $0.id == section.id }
            return try Self.review(section, remote: remote, rejected: rejects[section.id] ?? 0,
                                   replacing: incoming.purpose == .recoverySnapshot)
        }
        try Task.checkCancellation()
        // Derive the picker from the very same snapshots whose revisions are checked at apply.
        var conflicts: [RestoreConflict] = []
        if incoming.purpose != .recoverySnapshot,
           domains.contains(where: { ($0.id == .transactions || $0.id == .accounts) && $0.conflicts > 0 }) {
            let live = try snapshot(from: local)
            conflicts = try Self.corePlan(snapshot(from: incoming), liveAccounts: live.accounts,
                                          liveTransactions: live.transactions).conflicts
        }
        return ReviewedRestore(rowConflicts: conflicts, domains: domains, purpose: incoming.purpose, createdAt: incoming.createdAt,
                               bytes: data, reviewedRevision: local.sections.map(\.sha256), generation: generation)
    }

    private static func rows(_ section: DurabilitySection) throws -> [UUID: NSDictionary]? {
        guard let envelope = try JSONSerialization.jsonObject(with: section.payload) as? [String: Any],
              let array = envelope["value"] as? [[String: Any]] else { return nil }
        var result: [UUID: NSDictionary] = [:]
        for value in array {
            guard let raw = value["id"] as? String, let id = UUID(uuidString: raw) else { return nil }
            guard result[id] == nil else { throw DurabilityArchiveError.invalidPayload(section.id) }
            result[id] = value as NSDictionary
        }
        return result
    }

    private static func review(_ local: DurabilitySection, remote: DurabilitySection?,
                               rejected: Int, replacing: Bool) throws -> RestoreDomainReview {
        var added = 0, conflicts = 0, removed = 0
        var compound = false
        if let remote, local.sha256 != remote.sha256 {
            if let old = try rows(local), let new = try rows(remote) {
                for (id, value) in new {
                    if let existing = old[id] {
                        if existing != value { conflicts += 1 }
                    } else { added += 1 }
                }
                if replacing { removed = old.keys.filter { new[$0] == nil }.count }
            } else {
                compound = true
                if local.recordCount == 0 { added = remote.recordCount }
                else { conflicts = 1 }
                if replacing { removed = local.recordCount }
            }
        }
        return RestoreDomainReview(id: local.id, incoming: remote?.recordCount, additions: added,
                                   conflicts: conflicts, removals: removed, rejected: rejected, compound: compound)
    }

    /// Materialize exactly the reviewed policy. Source bytes and purpose stay immutable through apply.
    func applyReviewed(_ plan: ReviewedRestore, preferDomains: Set<DurabilityDomainID> = [],
                       preferIDs: Set<UUID> = [],
                       selectedRows: [DurabilityDomainID: Set<UUID>] = [:]) async throws {
        try Task.checkCancellation()
        guard try syncRecovery?.generation() == plan.generation else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        let registry = try await durabilityRegistry()
        let incoming = try await registry.validateArchive(plan.bytes)
        let local = try await registry.verifiedSource(forRestore: true)
        guard local.sections.map(\.sha256) == plan.reviewedRevision else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        let replacing = incoming.purpose == .recoverySnapshot
        let sections = try local.sections.map { current -> DurabilitySection in
            try Task.checkCancellation()
            guard let remote = incoming.sections.first(where: { $0.id == current.id }) else { return current }
            let prefer = preferDomains.contains(current.id) && plan.domains.contains {
                $0.id == current.id && $0.conflicts > 0
            }
            if replacing && current.id != .transactions { return remote }
            let remoteRows = try Self.rows(remote)
            if prefer && remoteRows == nil { return remote }
            let ids = remoteRows?.keys.map { $0 } ?? []
            let merged = try DurabilityDomainRegistry.mergedSection(
                local: current, incoming: remote,
                preferIncomingIDs: (prefer || replacing) ? Set(ids) : preferIDs.union(selectedRows[current.id] ?? [])
            )
            guard replacing else { return merged }
            // Recovery removes local-only rows but must never resurrect purged raw source text.
            let keep = Set(ids)
            let values = try DurabilityPayloadCoder.decode([Transaction].self, from: merged.payload)
                .value.filter { keep.contains($0.id) }
            return DurabilitySection(id: current.id, schemaVersion: current.schemaVersion,
                                     payload: try DurabilityPayloadCoder.encode(values, recordCount: values.count),
                                     recordCount: values.count)
        }
        let target = DurabilityArchive(createdAt: incoming.createdAt, purpose: .recoverySnapshot, sections: sections)
        let encoded = try DurabilityArchiveCoder.encode(target)
        try await registry.validateArchive(encoded)
        try Task.checkCancellation()
        guard try syncRecovery?.generation() == plan.generation else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        await restoreActivity?(true)
        do {
            try await withReset { [self] in
                let current = try await registry.verifiedSource(forRestore: true)
                guard current.sections.map(\.sha256) == plan.reviewedRevision else {
                    throw DurabilityArchiveError.restoreVerificationFailed
                }
                do {
                    try await registry.restoreReviewed(encoded, revision: plan.reviewedRevision, scope: plan.purpose)
                } catch {
                    try await afterDurabilityRestore?()
                    throw error
                }
                try await afterDurabilityRestore?()
            }
            await restoreActivity?(false)
        } catch {
            await restoreActivity?(false)
            throw error
        }
    }
}

enum BackupCopies {
    static let localDateKey = "ghawazi.backup.verified.local"
    static let cloudDateKey = "ghawazi.backup.verified.cloud"

    // Files remains the explicit route for saving a portable copy to another provider.
    static let automaticLocation = Location.local

    static func availableLocations(defaults: UserDefaults = .standard) -> [Location] {
        // Preserve discovery of a previously verified iCloud recovery copy on upgrade.
        defaults.object(forKey: cloudDateKey) is Date ? [.local, .cloud] : [.local]
    }

    enum Location: Hashable, Sendable {
        case local, cloud
        var key: String { self == .local ? localDateKey : cloudDateKey }
        func destination() async throws -> FileBackupDestination {
            switch self {
            case .local: return try FileBackupDestination.localFallback()
            case .cloud: return try FileBackupDestination.iCloudDocuments()
            }
        }
    }

    static func due(last: Date?, now: Date, minInterval: TimeInterval) -> Bool {
        guard let last else { return true }
        return last > now || now.timeIntervalSince(last) >= minInterval
    }

    @MainActor
    static func refresh(now: Date, minInterval: TimeInterval, defaults: UserDefaults,
                        makeService: (FileBackupDestination) -> BackupService) async throws {
        guard !PersistenceController.needsRecoveryRestore(defaults: defaults),
              !PersistenceController.isEphemeralFallback else { throw DurabilityArchiveError.restoreRecoveryRequired }
        try Task.checkCancellation()
        let location = automaticLocation
        let key = location.key
        guard due(last: defaults.object(forKey: key) as? Date, now: now, minInterval: minInterval) else { return }
        let file = try await location.destination()
        let previous = try await file.read()
        let digest = await digestOf(previous)
        // A copy from another device or a prior install has no local ownership receipt.
        // Do not silently replace it, even if its key happens to be available here.
        if let previous {
            let date = try await makeService(file).verifiedCopyDate(previous)
            let legacy = defaults.object(forKey: "ghawazi.backup.lastBackupAt") as? Date
            guard digest == defaults.string(forKey: key + ".digest")
                    || (date != nil && defaults.object(forKey: key) == nil && legacy == date) else {
                throw DurabilityArchiveError.restoreVerificationFailed
            }
        }
        let expected = FileManager.default.fileExists(atPath: file.url.path) ? digest : nil
        let checked = FileBackupDestination(url: file.url, expectedDigest: expected)
        let service = makeService(checked)
        _ = try await service.backUp(now: now)
        guard let written = try await file.read(),
              try await service.verifiedCopyDate(written) == now else {
            throw DurabilityArchiveError.restoreVerificationFailed
        }
        defaults.set(await digestOf(written), forKey: key + ".digest")
        defaults.set(now, forKey: key)
    }

    private static func digestOf(_ data: Data?) async -> String? { data.map(DurabilitySection.digest) }
}

extension BackupService {
    func verifiedCopyDate(_ data: Data) async throws -> Date? {
        let (inner, rejected) = try await inspectedArchive(data, password: nil)
        guard rejected.values.allSatisfy({ $0 == 0 }) else { throw BackupError.decodeFailed }
        let registry = try await durabilityRegistry()
        let archive = try await registry.validateArchive(inner)
        // Legacy CSV files do not carry reliable creation dates.
        return archive.purpose == .recoverySnapshot ? archive.createdAt : nil
    }
}
