// Optional CSV import: parses a CSV file into transactions for the import preview.
import Foundation

/// Turns a delimited CSV file into previewable, de-duplicated `Transaction`s and commits the ones
/// the user confirms. This is the v0.3.4 *nice-to-have* intake path; it must never compromise the
/// core, so it is **pure, offline, and deterministic** — no network, no AI, no Apple-UI dependency.
///
/// **Why CSV does not go through `IngestionService`.** That service exists to *parse ambiguous bank
/// text* (forwarded SMS) with the regex `ParsingEngine` and route low-confidence results to review.
/// CSV rows are already structured — amount, direction, date and merchant arrive in their own
/// columns — so there is nothing for a bank template to extract. CSV import is therefore "bulk
/// manual entry from a file": like `ManualEntryView`, it builds `Transaction`s directly against the
/// same money invariants and writes them straight to the repository at `.high` confidence. It does
/// **not** re-implement template parsing, and it does not touch the deterministic SMS pipeline.
///
/// **Preview then confirm.** Importing is two explicit steps so the user is never surprised by bulk
/// intake (PROJECT_DESCRIPTION trust principle): `makePreview` classifies every row — valid /
/// duplicate / invalid-with-reason — without writing anything; `commit` then persists only the
/// accepted rows. The UI shows the preview and the user confirms before `commit` runs.
///
/// **Dedupe.** A content signature (account + amount + currency + direction + timestamp + merchant)
/// catches both rows repeated *within* one file and rows that match a transaction *already stored*
/// (e.g. re-importing the same export). The signature is intentionally exact, matching the
/// `DuplicateDetector` philosophy: silently merging two genuinely distinct transactions loses real
/// money data, which is worse than occasionally keeping a near-duplicate. Unlike the SMS content
/// signature, this one *includes* the merchant, because CSV exports are frequently date-only and the
/// merchant is the field that keeps two same-day, same-amount rows distinct.
/// A `TransactionRepository` that can persist many transactions in **one** store write (PERF-04).
/// CSV `commit` uses this when available so a 500-row import is one SQLite transaction / one fsync
/// instead of 500. A store opts in by conforming and saving once after inserting all rows; stores
/// that don't conform still work via the per-row `insert` fallback.
public protocol BatchInsertingTransactionRepository: TransactionRepository {
    func insert(_ transactions: [Transaction]) async throws
}

public struct CSVImporter {

    /// Parsing options. Defaults target the common Gulf/English bank-export shape: a header row,
    /// comma delimiter, `.` decimal + `,` grouping, and a signed-ledger convention where a negative
    /// amount means money out.
    public struct Configuration: Sendable {
        /// Whether the first non-empty record names the columns. When `false`, columns are read
        /// positionally as `date, amount, direction, merchant, currency`.
        public var hasHeader: Bool
        /// Field separator. Comma by default; commas inside quoted fields are not separators.
        public var delimiter: Character
        /// How to read direction when a row has no explicit type column: with `negativeIsDebit`,
        /// a negative amount is a debit and a non-negative amount is a credit.
        public var signConvention: SignConvention
        /// Accepted date layouts, tried in order; the first that parses wins. Fixed `en_US_POSIX`
        /// parsing so a device's locale never changes the result.
        public var dateFormats: [String]
        /// Time zone date-only rows are anchored to. **Defaults to UTC** (ACC-21) so the same export
        /// yields the same absolute `Date` — and the same epoch-second dedupe signature — regardless of
        /// the device's timezone or travel. Override only if a file is known to be in a fixed local zone.
        public var dateTimeZone: TimeZone

        public enum SignConvention: Sendable { case negativeIsDebit }

        public init(
            hasHeader: Bool = true,
            delimiter: Character = ",",
            signConvention: SignConvention = .negativeIsDebit,
            dateFormats: [String] = Configuration.defaultDateFormats,
            dateTimeZone: TimeZone = TimeZone(identifier: "UTC") ?? .gmt
        ) {
            self.hasHeader = hasHeader
            self.delimiter = delimiter
            self.signConvention = signConvention
            self.dateFormats = dateFormats
            self.dateTimeZone = dateTimeZone
        }

        public static let defaultDateFormats: [String] = [
            "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm",
            "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd",
            // D4: accept "-" as well as "/" everywhere a date separator appears.
            "dd/MM/yyyy HH:mm", "dd-MM-yyyy HH:mm",
            "dd/MM/yyyy", "dd-MM-yyyy",
            // RPT-16: US-ordered (MM/dd) layouts are accepted too. Listed *after* the dd/MM ones so an
            // ambiguous (all-components ≤ 12) column defaults to dd/MM (Gulf/UK launch market); a per-file
            // heuristic (`dayMonthOrder`) inspects the whole date column up front and, for a column that is
            // unambiguously US-ordered, reorders these MM/dd layouts ahead so every row parses consistently.
            "MM/dd/yyyy HH:mm", "MM-dd-yyyy HH:mm",
            "MM/dd/yyyy", "MM-dd-yyyy",
            "yyyy/MM/dd", "yyyy-MM-dd"
        ]
    }

    /// Raised when a file cannot be structured at all (as opposed to a single bad row, which is
    /// reported per-row in the preview rather than thrown).
    public enum ImportError: Error, Equatable {
        /// No data rows were found.
        case emptyFile
        /// The header is missing a column the importer cannot proceed without.
        case missingColumns([String])
    }

    /// SEC-210: thrown when a parse exceeds `maxImportDuration` wall-clock and is aborted before finishing.
    /// A dedicated type (not a new `ImportError` case) so existing exhaustive `ImportError` switches keep
    /// compiling; callers that want a tailored message catch it explicitly, others fall to their generic
    /// "couldn't read this file" path.
    public struct ImportTimeout: Error, Equatable {
        public init() {}
    }

    /// SEC-203: hard cap on the number of records accepted from one import so a pathological or
    /// hostile file can't drive unbounded parse/classify work (and unbounded memory in the preview).
    /// Records beyond this are dropped and the preview is flagged `truncated` for the UI to surface.
    /// 100k rows is far beyond any real bank/personal-finance export while still bounding the work.
    static let maxImportRecords = 100_000

    /// SEC-210: wall-clock ceiling on a single import parse. SEC-203 bounds the *record count* and runs the
    /// parse off-main, but a pathological or hostile file (up to `maxImportRecords` rows of adversarial
    /// amount/date text) can still spin far longer than a user will wait. `classify` checks this deadline —
    /// and cooperative `Task` cancellation — at row boundaries and aborts with `.timedOut` so a bulk import
    /// can never hang the confirm flow. Deterministic and offline: a fixed ceiling, no network, no AI. The
    /// now-archived `CSVImportView` also exposed a user Cancel that cooperatively cancelled the same parse.
    static let maxImportDuration: TimeInterval = 30

    private let configuration: Configuration
    private let formatters: [DateFormatter]

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.formatters = configuration.dateFormats.map {
            Self.makeFormatter($0, timeZone: configuration.dateTimeZone)
        }
    }

    /// One `en_US_POSIX` formatter pinned to `timeZone` (ACC-21) so parsing is deterministic across
    /// devices/timezones; date-only rows are anchored to this zone, not `.current`.
    private static func makeFormatter(_ format: String, timeZone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = format
        return f
    }

    // MARK: - Off-main preview (PERF-18)

    /// Run the CPU-bound preview parse **off the main actor** and return the result.
    ///
    /// `makePreview` is a synchronous pipeline (record split, per-row build, date-format loops, dedupe
    /// set) that, when called from a `Task {}` spawned by a SwiftUI view, runs on the MainActor and
    /// blocks the UI for the whole parse (PERF-18). This convenience hops the work onto a detached
    /// executor: the view just `await`s it and assigns the result back on the main actor. The parse is
    /// reconstructed from the `Sendable` `Configuration` inside the task so no non-`Sendable` state
    /// (the cached `DateFormatter`s) crosses the boundary.
    public func makePreviewOffMain(
        csvText: String,
        account: Account,
        existing: [Transaction] = []
    ) async throws -> CSVImportPreview {
        let configuration = self.configuration
        return try await Self.runDetached {
            try CSVImporter(configuration: configuration)
                .makePreview(csvText: csvText, account: account, existing: existing)
        }
    }

    /// Off-main variant for the user-confirmed column-mapping path (PERF-18). See `makePreviewOffMain`.
    public func makePreviewOffMain(
        csvText: String,
        account: Account,
        layout: CSVColumnLayout,
        existing: [Transaction] = []
    ) async throws -> CSVImportPreview {
        let configuration = self.configuration
        return try await Self.runDetached {
            try CSVImporter(configuration: configuration)
                .makePreview(csvText: csvText, account: account, layout: layout, existing: existing)
        }
    }

    /// SEC-210: run `body` on a detached user-initiated task while still forwarding cooperative cancellation.
    /// `Task.detached` deliberately does **not** inherit the parent's cancellation, so a UI Cancel (or a
    /// cancelled awaiting task) would otherwise leave the off-main parse running to completion. This bridges
    /// the two: when the awaiting task is cancelled, `onCancel` cancels the detached task, whose `classify`
    /// loop then observes `Task.checkCancellation()` and throws `CancellationError`.
    private static func runDetached(
        _ body: @escaping @Sendable () throws -> CSVImportPreview
    ) async throws -> CSVImportPreview {
        let task = Task.detached(priority: .userInitiated) { try body() }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Existing-signature cache (PE-042)

    /// A precomputed dedupe-signature set for a fixed `existing` snapshot, so re-previews of the same
    /// stored transactions (column re-mapping, delimiter retry, every preview keystroke) don't re-lowercase
    /// every prior merchant. Build it **once** in view `@State` when the account's transactions are loaded
    /// and pass it to the cached `makePreview`/`makePreviewOffMain` overloads; rebuild it only when the
    /// underlying set changes. `Sendable` so it can cross the off-main `Task.detached` boundary.
    public struct ExistingSignatureCache: Sendable {
        let signatures: Set<Signature>

        /// Build the cache from the account's current transactions.
        public init(existing: [Transaction]) {
            self.signatures = CSVImporter.signatureSet(for: existing)
        }

        /// Number of distinct existing signatures (after merchant-case folding) — for tests/telemetry.
        public var count: Int { signatures.count }
    }

    /// Build a reusable existing-signature cache for `existing` (PE-042). Convenience over
    /// `ExistingSignatureCache(existing:)` for call sites that hold a `CSVImporter` instance.
    public func makeExistingSignatureCache(_ existing: [Transaction]) -> ExistingSignatureCache {
        ExistingSignatureCache(existing: existing)
    }

    // MARK: - Preview

    /// Auto-detected preview against a **precomputed** existing-signature cache (PE-042) — same result as
    /// `makePreview(csvText:account:existing:)` but without rebuilding the dedupe set each re-run.
    public func makePreview(
        csvText: String,
        account: Account,
        existing cache: ExistingSignatureCache
    ) throws -> CSVImportPreview {
        let (records, delimiter, truncated) = try splitRecords(csvText)
        let (columns, dataRecords) = autoColumns(records)
        try checkRequiredColumns(columns)
        return try classify(dataRecords, columns: columns, account: account,
                        existingSignatures: cache.signatures, delimiter: delimiter, truncated: truncated)
    }

    /// Explicit-layout preview against a precomputed existing-signature cache (PE-042).
    public func makePreview(
        csvText: String,
        account: Account,
        layout: CSVColumnLayout,
        existing cache: ExistingSignatureCache
    ) throws -> CSVImportPreview {
        let (records, delimiter, truncated) = try splitRecords(csvText)
        let columns = ColumnMap(roles: layout.mapping)
        let dataRecords: ArraySlice<[String]> = configuration.hasHeader ? records.dropFirst() : records[...]
        try checkRequiredColumns(columns)
        return try classify(dataRecords, columns: columns, account: account,
                        existingSignatures: cache.signatures, delimiter: delimiter, truncated: truncated)
    }

    /// Off-main auto-detected preview against a precomputed existing-signature cache (PE-042 + PERF-18).
    public func makePreviewOffMain(
        csvText: String,
        account: Account,
        existing cache: ExistingSignatureCache
    ) async throws -> CSVImportPreview {
        let configuration = self.configuration
        return try await Self.runDetached {
            try CSVImporter(configuration: configuration)
                .makePreview(csvText: csvText, account: account, existing: cache)
        }
    }

    /// Off-main explicit-layout preview against a precomputed existing-signature cache (PE-042 + PERF-18).
    public func makePreviewOffMain(
        csvText: String,
        account: Account,
        layout: CSVColumnLayout,
        existing cache: ExistingSignatureCache
    ) async throws -> CSVImportPreview {
        let configuration = self.configuration
        return try await Self.runDetached {
            try CSVImporter(configuration: configuration)
                .makePreview(csvText: csvText, account: account, layout: layout, existing: cache)
        }
    }

    /// Classify every data row without writing anything. All rows post to `account`, which supplies
    /// the account id and the default currency (a row's optional currency column must match it).
    /// `existing` is the set of transactions already stored that this batch should be deduplicated
    /// against — typically the account's current transactions; pass `[]` to dedupe only within the file.
    public func makePreview(
        csvText: String,
        account: Account,
        existing: [Transaction] = []
    ) throws -> CSVImportPreview {
        let (records, delimiter, truncated) = try splitRecords(csvText)
        let (columns, dataRecords) = autoColumns(records)
        try checkRequiredColumns(columns)
        return try classify(dataRecords, columns: columns, account: account, existing: existing, delimiter: delimiter, truncated: truncated)
    }

    /// Preview with a **user-confirmed** column mapping (the column-mapping UI, v0.13.7) instead of the
    /// auto-detected one — for foreign-app exports whose headers Ghawazi can't resolve on its own.
    public func makePreview(
        csvText: String,
        account: Account,
        layout: CSVColumnLayout,
        existing: [Transaction] = []
    ) throws -> CSVImportPreview {
        let (records, delimiter, truncated) = try splitRecords(csvText)
        let columns = ColumnMap(roles: layout.mapping)
        let dataRecords: ArraySlice<[String]> = configuration.hasHeader ? records.dropFirst() : records[...]
        try checkRequiredColumns(columns)
        return try classify(dataRecords, columns: columns, account: account, existing: existing, delimiter: delimiter, truncated: truncated)
    }

    /// Detect the header names + auto-mapped roles, for the column-mapping UI to display and let the user
    /// correct before importing. Throws `.emptyFile` for an empty file.
    public func detectLayout(csvText: String) throws -> CSVColumnLayout {
        // PERF-16: layout detection only needs the first record, so parse just that one record instead
        // of walking the entire file (which `splitRecords` would do). The caller should also cache the
        // result in @State rather than recomputing inside a sheet's view builder.
        let cleaned = stripBOM(csvText)
        let delimiter = configuration.delimiter != "," ? configuration.delimiter
            : (Self.sniffDelimiter(in: cleaned) ?? ",")
        let firstRecords = Self.parseRecords(cleaned, delimiter: delimiter, maxRecords: 1)
            .filter { record in record.contains { !$0.trimmed.isEmpty } }
        guard let first = firstRecords.first else { throw ImportError.emptyFile }
        if configuration.hasHeader {
            return CSVColumnLayout(headers: first.map { $0.trimmed }, mapping: ColumnMap(header: first).asRoles)
        }
        let count = first.count
        return CSVColumnLayout(headers: (0..<count).map { "Column \($0 + 1)" }, mapping: ColumnMap.positional.asRoles)
    }

    // MARK: - Preview internals (shared by auto + explicit-layout paths)

    /// Split the CSV into non-empty records, resolving the delimiter (honor an explicit non-comma delimiter;
    /// otherwise sniff comma/semicolon/tab). Throws `.emptyFile` when nothing usable remains.
    ///
    /// SEC-203: parses at most `maxImportRecords + 1` records so a huge file can't force an unbounded
    /// parse; when more than the cap survive filtering, the surplus is dropped and `truncated` is `true`
    /// so the preview/UI can tell the user their file was cut off rather than silently importing a prefix.
    private func splitRecords(_ csvText: String) throws -> (records: [[String]], delimiter: Character, truncated: Bool) {
        let cleaned = stripBOM(csvText)
        let delimiter = configuration.delimiter != "," ? configuration.delimiter
            : (Self.sniffDelimiter(in: cleaned) ?? ",")
        // A header row (when present) is metadata, not a data record, so the cap applies to data rows:
        // allow `maxImportRecords` data rows plus the header before declaring truncation. Parse one
        // record past the limit so surviving `> limit` unambiguously means the file exceeded the cap.
        let limit = configuration.hasHeader ? Self.maxImportRecords + 1 : Self.maxImportRecords
        var records = Self.parseRecords(cleaned, delimiter: delimiter, maxRecords: limit + 1)
            .filter { record in record.contains { !$0.trimmed.isEmpty } }
        guard !records.isEmpty else { throw ImportError.emptyFile }
        let truncated = records.count > limit
        if truncated { records = Array(records.prefix(limit)) }
        return (records, delimiter, truncated)
    }

    /// Auto-detected columns + the data rows (header dropped when present).
    private func autoColumns(_ records: [[String]]) -> (ColumnMap, ArraySlice<[String]>) {
        if configuration.hasHeader { return (ColumnMap(header: records[0]), records.dropFirst()) }
        return (ColumnMap.positional, records[...])
    }

    private func checkRequiredColumns(_ columns: ColumnMap) throws {
        var missing: [String] = []
        if columns.date == nil { missing.append("date") }
        // A single amount column OR a debit/credit two-column layout satisfies the amount requirement.
        if columns.amount == nil && columns.debitAmount == nil && columns.creditAmount == nil { missing.append("amount") }
        guard missing.isEmpty else { throw ImportError.missingColumns(missing) }
    }

    /// Classify every data row (valid / duplicate / invalid) against `columns`, seeding dedupe with
    /// `existing` and growing it as rows are accepted.
    private func classify(
        _ dataRecords: ArraySlice<[String]>,
        columns: ColumnMap,
        account: Account,
        existing: [Transaction],
        delimiter: Character,
        truncated: Bool = false
    ) throws -> CSVImportPreview {
        // PE-042: building the existing-signature set lowercases every prior merchant, which is a full
        // O(existing) re-map on **every** preview re-run (each mapping keystroke, layout change, etc.).
        // `ExistingSignatureCache` lets a caller compute that set **once** for a stable `existing` array
        // and reuse it across re-previews; the plain entry points still build it inline for compatibility.
        try classify(dataRecords, columns: columns, account: account,
                     existingSignatures: Self.signatureSet(for: existing), delimiter: delimiter, truncated: truncated)
    }

    /// Classify rows against a **precomputed** existing-signature set (PE-042). Used by the cached
    /// preview path so the lowercased-merchant signature map is built once per `existing` snapshot
    /// rather than per preview re-run. `existingSignatures` is copied before mutation so the caller's
    /// cached set is never grown by in-file accepts.
    private func classify(
        _ dataRecords: ArraySlice<[String]>,
        columns: ColumnMap,
        account: Account,
        existingSignatures: Set<Signature>,
        delimiter: Character,
        truncated: Bool = false
    ) throws -> CSVImportPreview {
        var seen = existingSignatures
        var rows: [CSVImportPreview.Row] = []
        // PERF-313: exactly one preview row is appended per data record, so pre-size the accumulator to
        // avoid repeated reallocation while classifying a multi-thousand-row import.
        rows.reserveCapacity(dataRecords.count)
        // RPT-16: resolve one dd/MM-vs-MM/dd ordering for the whole file *before* parsing any row, so a
        // single file parses consistently instead of per-row guessing. The chosen order is baked into the
        // formatter list every row then uses.
        let formatters = perFileFormatters(forDateColumn: dateColumn(of: dataRecords, columns: columns))
        // SEC-210: bound the whole row loop by wall-clock and by cooperative cancellation. Both are checked
        // on a coarse row stride (every 512 rows) so the Date()/cancellation overhead stays off the hot path
        // while still aborting a pathological file — or a user Cancel — within a fraction of a second.
        let deadline = Date().addingTimeInterval(Self.maxImportDuration)
        for (offset, fields) in dataRecords.enumerated() {
            if offset & 0x1FF == 0 {
                try Task.checkCancellation()
                if Date() >= deadline { throw ImportTimeout() }
            }
            let lineNumber = offset + 1
            let raw = fields.joined(separator: String(delimiter))
            switch buildTransaction(from: fields, columns: columns, account: account, formatters: formatters) {
            case .failure(let reason):
                rows.append(.init(id: lineNumber, rawLine: raw, status: .invalid(reason), transaction: nil))
            case .success(let transaction):
                let sig = Self.signature(for: transaction)
                if seen.contains(sig) {
                    rows.append(.init(id: lineNumber, rawLine: raw, status: .duplicate, transaction: nil))
                } else {
                    seen.insert(sig)
                    rows.append(.init(id: lineNumber, rawLine: raw, status: .valid, transaction: transaction))
                }
            }
        }
        return CSVImportPreview(rows: rows, truncated: truncated)
    }

    // MARK: - Commit

    /// Persist exactly the rows the preview marked `.valid`. Idempotent with respect to the preview:
    /// duplicates and invalid rows are never written. Returns a summary for the confirmation UI.
    @discardableResult
    public func commit(
        _ preview: CSVImportPreview,
        into repository: any TransactionRepository
    ) async throws -> CSVImportSummary {
        let toImport = preview.transactionsToImport
        // PERF-04: prefer a single batched write (one SQLite transaction / one fsync) when the
        // repository supports it; fall back to per-row insert otherwise so the API stays compatible.
        if let batch = repository as? any BatchInsertingTransactionRepository {
            try await batch.insert(toImport)
        } else {
            for transaction in toImport {
                try await repository.insert(transaction)
            }
        }
        return CSVImportSummary(
            imported: toImport.count,
            skippedDuplicates: preview.duplicateCount,
            invalid: preview.invalidCount
        )
    }

    // MARK: - Row → Transaction

    /// Outcome of building one row: either the `Transaction` or a human-readable reason it failed.
    /// A dedicated enum (rather than `Result<Transaction, String>`) because `Result.Failure` must be
    /// an `Error`, and here the failure payload is a user-facing message, not an error value.
    enum RowBuild {
        case success(Transaction)
        case failure(String)
    }

    /// Build one `Transaction` from a record, or a human-readable reason it could not be built.
    /// Mirrors `ManualEntryDraft`'s money rule: the amount is stored as **positive** minor units and
    /// `direction` carries the sign, so a zero/empty amount is rejected rather than silently posted.
    private func buildTransaction(
        from fields: [String],
        columns: ColumnMap,
        account: Account,
        formatters: [DateFormatter]
    ) -> RowBuild {
        // Two-money-column layout (YNAB Outflow/Inflow, bank Debit/Credit, MoneyWiz Withdrawal/Deposit):
        // used when there is no single amount column but a debit and/or credit amount column. v0.13.7.
        if columns.amount == nil, columns.debitAmount != nil || columns.creditAmount != nil {
            return buildFromTwoColumns(from: fields, columns: columns, account: account, formatters: formatters)
        }

        // Date (required).
        guard let dateStr = columns.value(.date, in: fields), !dateStr.isEmpty else {
            return .failure("Missing date.")
        }
        guard let date = parseDate(dateStr, using: formatters) else {
            return .failure("Unrecognized date \"\(dateStr)\".")
        }

        // Amount (required) — split into sign + magnitude.
        guard let amountStr = columns.value(.amount, in: fields), !amountStr.isEmpty else {
            return .failure("Missing amount.")
        }
        guard let amount = Self.normalizedAmount(amountStr, maxFractionDigits: account.currency.minorUnitScale) else {
            return .failure("Invalid amount \"\(amountStr)\".")
        }

        // Currency: account currency by default; an explicit column must agree with it.
        var currency = account.currency
        if let code = columns.value(.currency, in: fields), !code.isEmpty {
            switch Self.resolveRowCurrency(code, account: account) {
            case .failure(let reason): return .failure(reason)
            case .success(let resolved): currency = resolved
            }
        }

        // Direction: an explicit type column wins; otherwise infer from the amount's sign.
        let direction: TransactionDirection
        if let typeStr = columns.value(.direction, in: fields), !typeStr.isEmpty {
            guard let parsed = Self.parseDirection(typeStr) else {
                return .failure("Unrecognized type \"\(typeStr)\".")
            }
            direction = parsed
        } else {
            switch configuration.signConvention {
            case .negativeIsDebit:
                direction = amount.negative ? .debit : .credit
            }
        }

        // Magnitude → Money (same scale-aware parse the rest of the app uses).
        let money: Money
        do {
            money = try Money(decimalString: amount.magnitude, currency: currency)
        } catch {
            return .failure("Invalid amount \"\(amountStr)\".")
        }
        guard money.amountMinor > 0 else {
            return .failure("Amount must be greater than zero.")
        }

        let merchant = Self.sanitizedMerchant(columns.value(.merchant, in: fields))

        return .success(Transaction(
            accountId: account.id,
            amount: money,
            direction: direction,
            date: date,
            merchantName: merchant,
            confidence: .high   // CSV rows are user-supplied structured data, like manual entry
        ))
    }

    /// Build a row from a two-money-column layout: a debit and/or credit amount column, exactly one of
    /// which carries the value per row (the empty side is blank or 0). Direction comes from which side is
    /// populated, so there is no sign convention or type column to read. v0.13.7.
    private func buildFromTwoColumns(from fields: [String], columns: ColumnMap, account: Account, formatters: [DateFormatter]) -> RowBuild {
        guard let dateStr = columns.value(.date, in: fields), !dateStr.isEmpty else { return .failure("Missing date.") }
        guard let date = parseDate(dateStr, using: formatters) else { return .failure("Unrecognized date \"\(dateStr)\".") }

        var currency = account.currency
        if let code = columns.value(.currency, in: fields), !code.isEmpty {
            switch Self.resolveRowCurrency(code, account: account) {
            case .failure(let reason): return .failure(reason)
            case .success(let resolved): currency = resolved
            }
        }

        let debit = columns.value(.debitAmount, in: fields).flatMap { Self.positiveMagnitude($0, maxFractionDigits: currency.minorUnitScale) }
        let credit = columns.value(.creditAmount, in: fields).flatMap { Self.positiveMagnitude($0, maxFractionDigits: currency.minorUnitScale) }
        let direction: TransactionDirection
        let magnitude: String
        switch (debit, credit) {
        case let (value?, nil):  direction = .debit;  magnitude = value
        case let (nil, value?):  direction = .credit; magnitude = value
        case (nil, nil):         return .failure("Row has no debit or credit amount.")
        case (.some, .some):     return .failure("Row has both a debit and a credit amount.")
        }

        let money: Money
        do { money = try Money(decimalString: magnitude, currency: currency) }
        catch { return .failure("Invalid amount \"\(magnitude)\".") }
        guard money.amountMinor > 0 else { return .failure("Amount must be greater than zero.") }

        let merchant = Self.sanitizedMerchant(columns.value(.merchant, in: fields))
        return .success(Transaction(accountId: account.id, amount: money, direction: direction, date: date,
                                    merchantName: merchant, confidence: .high))
    }

    /// The magnitude of a money cell when present and non-zero, else `nil` — so a "0.00" in the empty side
    /// of a two-column layout is treated as absent. Reuses `normalizedAmount` (strips grouping/symbols).
    static func positiveMagnitude(_ raw: String, maxFractionDigits: Int) -> String? {
        guard let parsed = normalizedAmount(raw, maxFractionDigits: maxFractionDigits),
              let value = Double(parsed.magnitude), value > 0 else { return nil }
        return parsed.magnitude
    }

    /// Sniff the field delimiter from the first non-empty line: the most frequent of comma / semicolon /
    /// tab, or `nil` when none appears (a single-column file). Quote-aware — only delimiters *outside*
    /// double-quoted fields are counted, so a semicolon/tab file whose first line is a single quoted
    /// header field containing commas (e.g. `"Date, posted";Amount`) is not mis-sniffed as comma (RPT-12).
    /// Escaped quotes (`""`) inside a quoted field don't reopen it for counting purposes; that only
    /// affects whether a *later* delimiter is seen as in/out of quotes, which the toggle handles correctly.
    static func sniffDelimiter(in text: String) -> Character? {
        let firstLine = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).first.map(String.init) ?? text
        let candidates: [Character] = [",", ";", "\t"]
        var counts: [Character: Int] = [:]
        var inQuotes = false
        for ch in firstLine {
            if ch == "\"" {
                inQuotes.toggle()
            } else if !inQuotes, candidates.contains(ch) {
                counts[ch, default: 0] += 1
            }
        }
        let scored = candidates.map { ch in (ch, counts[ch] ?? 0) }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 > 0 else { return nil }
        return best.0
    }

    private func parseDate(_ string: String, using formatters: [DateFormatter]) -> Date? {
        for formatter in formatters {
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }

    // MARK: - Per-file dd/MM vs MM/dd disambiguation (RPT-16)

    /// Whether a file's ambiguous slash/dash dates read day-first (dd/MM, Gulf/UK) or month-first (MM/dd, US).
    enum DayMonthOrder: Sendable { case dayFirst, monthFirst }

    /// The trimmed values of the date column across all data rows, for the per-file heuristic. Empty when
    /// there is no date column (the required-columns check would already have failed in that case).
    private func dateColumn(of dataRecords: ArraySlice<[String]>, columns: ColumnMap) -> [String] {
        guard let index = columns.date else { return [] }
        return dataRecords.compactMap { fields in
            guard index < fields.count else { return nil }
            let value = fields[index].trimmed
            return value.isEmpty ? nil : value
        }
    }

    /// The formatter list this file's rows should use. For a day-first file (the Gulf/UK default) this is
    /// the instance's cached formatters, whose dd/MM layouts already precede the MM/dd ones. For a file the
    /// heuristic reads as unambiguously US-ordered, the MM/dd layouts are moved ahead so even its
    /// all-≤12 rows parse month-first — instead of dd/MM silently swapping day and month.
    private func perFileFormatters(forDateColumn dates: [String]) -> [DateFormatter] {
        switch dayMonthOrder(forDateColumn: dates) {
        case .dayFirst:
            return formatters
        case .monthFirst:
            return Self.reorderMonthFirst(configuration.dateFormats)
                .map { Self.makeFormatter($0, timeZone: configuration.dateTimeZone) }
        }
    }

    /// Decide dd/MM vs MM/dd for the whole date column from the tokens themselves:
    ///   • a first component > 12 can only be a day → day-first (dd/MM);
    ///   • otherwise a second component > 12 forces the first to be the month → month-first (MM/dd).
    /// The strongest signal wins, day-first ahead of month-first when a file is internally inconsistent, and
    /// a fully ambiguous column (every component ≤ 12) defaults to **dd/MM** — the Gulf/UK launch market.
    /// Year-first (ISO) tokens are order-independent and contribute no evidence.
    func dayMonthOrder(forDateColumn dates: [String]) -> DayMonthOrder {
        var sawMonthFirstEvidence = false
        for raw in dates {
            guard let (first, second) = Self.firstTwoDateComponents(in: raw) else { continue }
            if first > 12 { return .dayFirst }          // unambiguous day-first token — decisive
            if second > 12 { sawMonthFirstEvidence = true }
        }
        return sawMonthFirstEvidence ? .monthFirst : .dayFirst
    }

    /// The first two integer components of a date token (day/month or month/day), or `nil` when the token
    /// is year-first (a leading 4-digit group) or has fewer than two numeric groups — neither yields
    /// ordering evidence. Only ASCII digits are considered; the strict `en_US_POSIX` parse downstream would
    /// reject non-ASCII digits anyway.
    static func firstTwoDateComponents(in raw: String) -> (first: Int, second: Int)? {
        var groups: [String] = []
        var current = ""
        for ch in raw {
            if ch.isASCII && ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                groups.append(current); current = ""
                if groups.count >= 2 { break }
            }
        }
        if groups.count < 2, !current.isEmpty { groups.append(current) }
        guard groups.count >= 2 else { return nil }
        if groups[0].count == 4 { return nil }   // year-first (ISO) — order-independent
        guard let first = Int(groups[0]), let second = Int(groups[1]) else { return nil }
        return (first, second)
    }

    private static func isDayFirstLayout(_ format: String) -> Bool {
        format.contains("dd/MM") || format.contains("dd-MM")
    }
    private static func isMonthFirstLayout(_ format: String) -> Bool {
        format.contains("MM/dd") || format.contains("MM-dd")
    }

    /// Reorder a format list so month-first (MM/dd) layouts precede day-first (dd/MM) ones, keeping
    /// unambiguous (year-first / time-only) layouts in their original lead position. Used only for a file
    /// the heuristic reads as US-ordered; the default (day-first) path leaves the configured order untouched.
    static func reorderMonthFirst(_ formats: [String]) -> [String] {
        let unambiguous = formats.filter { !isDayFirstLayout($0) && !isMonthFirstLayout($0) }
        let monthFirst = formats.filter { isMonthFirstLayout($0) }
        let dayFirst = formats.filter { isDayFirstLayout($0) }
        return unambiguous + monthFirst + dayFirst
    }

    // MARK: - Dedupe signature

    /// Exact content key for a CSV-derived transaction (timestamp to the second). Includes the
    /// merchant — see the type doc for why CSV dedupe differs from the SMS content signature.
    struct Signature: Hashable, Sendable {
        let accountId: UUID
        let amountMinor: Int64
        let currencyCode: String
        let direction: TransactionDirection
        let dateEpochSeconds: Int64
        let merchant: String
    }

    static func signature(for transaction: Transaction) -> Signature {
        Signature(
            accountId: transaction.accountId,
            amountMinor: transaction.amount.amountMinor,
            currencyCode: transaction.amount.currency.code,
            direction: transaction.direction,
            // Truncate (floor) to the whole second, not round-to-nearest: rounding is non-monotone at the
            // half-second boundary, so 10:00:00.6 and 10:00:01.4 would collide while 10:00:00.4/00.6 split
            // into different buckets — flooring is deterministic and matches for both the imported row and
            // the stored snapshot (RPT-10). Both sides go through this same function.
            dateEpochSeconds: Int64(transaction.date.timeIntervalSince1970.rounded(.down)),
            merchant: (transaction.merchantName ?? "").lowercased()
        )
    }

    /// Build the dedupe-signature set for an `existing` snapshot once (PE-042). This is the lowercasing,
    /// allocating step the preview previously redid on every re-run; lift it out so a UI that re-previews
    /// the same stored set (column re-mapping, delimiter retry) pays it a single time. See
    /// `ExistingSignatureCache` for the keep-it-once-across-previews wrapper.
    static func signatureSet(for existing: [Transaction]) -> Set<Signature> {
        var set = Set<Signature>(minimumCapacity: existing.count)
        for transaction in existing { set.insert(signature(for: transaction)) }
        return set
    }

    // MARK: - Currency resolution

    /// Outcome of resolving a CSV row's currency column. A dedicated enum (not `Result`) because the
    /// failure payload is a user-facing message, mirroring `RowBuild` — `Result.Failure` must be `Error`.
    enum CurrencyResolution {
        case success(Currency)
        case failure(String)
    }

    /// Resolve a row's currency-column value against the account's currency. The row currency must
    /// match the account by **code** AND by **minor-unit scale** (ACC-18): comparing only the code
    /// missed the case where an unknown code silently resolves to a different (2-decimal) scale than
    /// the account, which would mis-scale the amount by 10x/1000x and import as high confidence.
    static func resolveRowCurrency(_ code: String, account: Account) -> CurrencyResolution {
        let rowCurrency = Currency(code: code)
        guard rowCurrency.code == account.currency.code else {
            return .failure("Row currency \(rowCurrency.code) doesn't match account currency \(account.currency.code).")
        }
        guard rowCurrency.minorUnitScale == account.currency.minorUnitScale else {
            return .failure("Row currency \(rowCurrency.code) has an unexpected decimal scale; cannot import safely.")
        }
        return .success(rowCurrency)
    }

    // MARK: - Field normalization

    /// SEC-205: strip control characters and Unicode bidi *override/embedding/isolate* controls from an
    /// imported free-text field (merchant/description) before it is stored and later displayed.
    ///
    /// Removed:
    ///   • C0/C1 control characters (U+0000–U+001F, U+007F–U+009F) except `\t` (a tab is harmless once
    ///     the field is stored) — these corrupt display/logs and can smuggle a NUL into stored text;
    ///   • explicit bidi controls U+202A–U+202E (LRE/RLE/PDF/LRO/RLO), U+2066–U+2069 (LRI/RLI/FSI/PDI),
    ///     and the invisible marks U+200E/U+200F/U+061C — a merchant like "gnp.exe" wrapped in an
    ///     RLO can be made to *display* as "exe.png", a classic bidi spoof.
    ///
    /// This does **not** harm Arabic/RTL correctness: legitimate Arabic text is laid out RTL by the
    /// Unicode Bidi Algorithm from the letters themselves — it does not require these override controls,
    /// which only appear when someone is forcing/overriding the natural direction. Ordinary Arabic
    /// letters, marks, and punctuation pass through unchanged.
    static func sanitizeImportedText(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            let v = scalar.value
            switch v {
            case 0x09:                       // tab — keep (benign once stored)
                out.append(scalar)
            case 0x00...0x1F, 0x7F...0x9F:   // other C0/C1 control characters — drop
                continue
            case 0x200E, 0x200F, 0x061C:     // LRM / RLM / ALM directional marks — drop
                continue
            case 0x202A...0x202E:            // LRE / RLE / PDF / LRO / RLO — drop
                continue
            case 0x2066...0x2069:            // LRI / RLI / FSI / PDI isolates — drop
                continue
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// SEC-205: sanitize a raw merchant/description cell for storage — strip control/bidi controls, then
    /// re-trim (a dropped control char can leave leading/trailing whitespace) and collapse an empty
    /// result to `nil` so a field that was *only* control characters isn't stored as an empty merchant.
    static func sanitizedMerchant(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeImportedText(raw).trimmed
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Fold Eastern Arabic-Indic (U+0660–0669) and Persian (U+06F0–06F9) digits to ASCII 0-9 (ACC-06).
    /// Other characters pass through unchanged. Applied before any amount parse so an Arabic-numeral
    /// amount (plausible in an Arabic-first Oman app, and a CSV that calls `Money` directly) is read
    /// rather than silently rejected by the strict ASCII `Int64` parse downstream.
    static func foldEasternDigits(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x0660...0x0669: out.unicodeScalars.append(Unicode.Scalar(scalar.value - 0x0660 + 0x30)!)
            case 0x06F0...0x06F9: out.unicodeScalars.append(Unicode.Scalar(scalar.value - 0x06F0 + 0x30)!)
            default:              out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Split an amount field into its magnitude (ASCII digits + a single `.` decimal point) and whether
    /// it is negative. Strips grouping separators, currency codes/symbols, and surrounding parentheses
    /// (the accounting negative).
    ///
    /// **Decimal convention is detected, not assumed (ACC-07).** A European/Arabic-locale export using
    /// `,` as the decimal separator ('1,50' meaning one-and-a-half) must not be flattened to '150'. We
    /// decide per field: if both `.` and `,` appear, the **last** separator is the decimal and the other
    /// is grouping; if only one separator type appears, a single occurrence with ≤ `maxFractionDigits`
    /// trailing digits (the currency's scale — 3 for OMR, 2 for USD) is the decimal, otherwise grouping.
    /// Currency-awareness is essential: OMR '12.500' is 12.500 rial = 12500 baisa, not 12500 (ACC-07/ACC-18).
    /// Eastern digits are folded first (ACC-06).
    static func normalizedAmount(_ raw: String, maxFractionDigits: Int) -> (magnitude: String, negative: Bool)? {
        var s = foldEasternDigits(raw.trimmed)
        guard !s.isEmpty else { return nil }

        var negative = false
        if s.hasPrefix("(") && s.hasSuffix(")") {
            negative = true
            s = String(s.dropFirst().dropLast())
        }
        // Sign is only the leading `-`/`+` on the trimmed numeric core, not *any* hyphen in the field:
        // a reference/phone fragment like `-5.00 REF 1-2` or a merchant-contaminated `1-800` must not
        // flip a positive credit into a debit (RPT-15). Skip any leading currency symbol/letters/spaces
        // before reading the sign, and don't double-negate a value already un-parenthesized above.
        if !negative {
            if let first = s.trimmed.drop(while: { !($0 == "-" || $0 == "+") && !($0.isASCII && $0.isNumber) }).first {
                if first == "-" { negative = true }
            }
        }

        // Locate the decimal separator (if any), then keep only ASCII digits + that one separator as ".".
        let decimalSeparator = detectDecimalSeparator(in: s, maxFractionDigits: maxFractionDigits)

        var magnitude = ""
        var sawDecimal = false
        for ch in s {
            if let decimalSeparator, ch == decimalSeparator, !sawDecimal {
                magnitude.append(".")
                sawDecimal = true
            } else if ch.isASCII && ch.isNumber {
                magnitude.append(ch)
            }
            // grouping separators, spaces, "+", "-", currency letters/symbols are ignored
        }
        return magnitude.isEmpty ? nil : (magnitude, negative)
    }

    /// Which character (`.` or `,`) acts as the decimal separator in `s`, or `nil` when there is none.
    /// See `normalizedAmount` for the rule. Only `.` and `,` are considered.
    static func detectDecimalSeparator(in s: String, maxFractionDigits: Int) -> Character? {
        let lastDot = s.lastIndex(of: ".")
        let lastComma = s.lastIndex(of: ",")
        switch (lastDot, lastComma) {
        case (nil, nil):
            return nil
        case let (dot?, comma?):
            // Both present: the rightmost is the decimal, the other is grouping.
            return dot > comma ? "." : ","
        case (.some, nil):
            return decimalIfSingleFraction(s, separator: ".", maxFractionDigits: maxFractionDigits)
        case (nil, .some):
            return decimalIfSingleFraction(s, separator: ",", maxFractionDigits: maxFractionDigits)
        }
    }

    /// Classify a lone separator as decimal or grouping, currency-scale-aware:
    ///   • ≤ `maxFractionDigits` trailing digits → decimal ('1,50'/'1.50' at scale 2; OMR '12.500' at scale 3);
    ///   • exactly 3 trailing digits beyond the scale → a single thousands group → grouping ('1,500'/'1.500'
    ///     for a 2-scale currency = 1500);
    ///   • otherwise (too many fraction digits and not a clean group, e.g. OMR '1.2345') → keep it a DECIMAL
    ///     so `Money.parse` rejects it as over-precise, instead of silently stripping the point and inflating
    ///     the amount (which would import an invalid '1.2345' as 12345).
    private static func decimalIfSingleFraction(_ s: String, separator: Character, maxFractionDigits: Int) -> Character? {
        let parts = s.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }  // more than one occurrence → grouping
        let integerDigits = parts[0].filter { $0.isASCII && $0.isNumber }
        let fraction = parts[1].filter { $0.isASCII && $0.isNumber }
        // RPT-11: at scale ≥ 3 a lone `,` with exactly 3 trailing digits collides with the currency's own
        // fraction width ('1,500' vs OMR '12.500'), so the `≤ maxFractionDigits` branch below would misread a
        // US/European thousands group '1,500' as 1.500 rial — a silent 1000× under-read on the launch currency.
        // The app's convention is `,`-is-grouping (Configuration doc): treat a lone comma whose left side is a
        // clean 1–3 digit thousands lead ('1,500'/'12,500'/'123,500') as grouping. A lone `.` is unaffected, so
        // OMR '12.500'/'0.250' still parse as 3-decimal amounts.
        if separator == ",", fraction.count == 3, maxFractionDigits >= 3,
           (1...3).contains(integerDigits.count), integerDigits.contains(where: { $0 != "0" }) {
            return nil  // '1,500' → thousands group → grouping
        }
        if fraction.count <= maxFractionDigits { return separator }  // valid-precision decimal
        if fraction.count == 3 { return nil }                         // a lone group of three → grouping
        return separator                                              // over-precise → decimal (Money rejects)
    }

    /// Map a free-text type token to a direction; `nil` when it is not a recognized debit/credit word.
    /// Covers English, foreign-app, and Arabic tokens (مدين/سحب/خصم · دائن/إيداع/راتب).
    static func parseDirection(_ raw: String) -> TransactionDirection? {
        switch raw.trimmed.lowercased() {
        case "debit", "dr", "d", "expense", "out", "outflow", "withdrawal", "purchase", "payment",
             "spent", "transfer out", "مدين", "سحب", "خصم", "مسحوب":
            return .debit
        case "credit", "cr", "c", "income", "in", "inflow", "deposit", "refund", "received",
             "salary", "transfer in", "دائن", "إيداع", "راتب", "مودع":
            return .credit
        // T1: our own CSV export writes the bare rawValue "transfer" for internal moves; accept it (and
        // the MSA token) so an exported transfer round-trips instead of being rejected as unrecognized.
        case "transfer", "تحويل":
            return .transfer
        default:
            return nil
        }
    }

    private func stripBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    // MARK: - RFC-4180 record splitting

    /// Split CSV text into records of fields, honoring double-quoted fields that may contain the
    /// delimiter, embedded newlines, and escaped quotes (`""`). Handles `\n`, `\r\n`, and `\r`.
    ///
    /// When `maxRecords` is set, parsing stops after that many records — PERF-16 layout detection only
    /// needs the first record and must not walk the whole file.
    ///
    /// PERF-17: iterates `unicodeScalars` instead of building an `Array(text)` of grapheme `Character`s,
    /// dropping a multi-MB transient copy on large imports. Quote/delimiter/newline are single ASCII
    /// scalars, so scalar-level scanning is exact for the CSV grammar; other scalars are appended verbatim.
    static func parseRecords(_ text: String, delimiter: Character, maxRecords: Int? = nil) -> [[String]] {
        var records: [[String]] = []
        var record: [String] = []
        var field = ""
        field.reserveCapacity(32)
        var inQuotes = false

        let delimiterScalar = delimiter.unicodeScalars.first
        let quote: Unicode.Scalar = "\""
        let cr: Unicode.Scalar = "\r"
        let lf: Unicode.Scalar = "\n"

        func endField() { record.append(field); field = ""; field.reserveCapacity(32) }
        func endRecord() { endField(); records.append(record); record = [] }

        let scalars = text.unicodeScalars
        var i = scalars.startIndex
        let end = scalars.endIndex

        while i < end {
            if let maxRecords, records.count >= maxRecords { return records }
            let c = scalars[i]
            if inQuotes {
                if c == quote {
                    let next = scalars.index(after: i)
                    if next < end && scalars[next] == quote {
                        field.unicodeScalars.append(quote); i = scalars.index(after: next); continue
                    }
                    inQuotes = false; i = scalars.index(after: i); continue
                }
                field.unicodeScalars.append(c); i = scalars.index(after: i)
            } else if c == quote {
                inQuotes = true; i = scalars.index(after: i)
            } else if let delimiterScalar, c == delimiterScalar {
                endField(); i = scalars.index(after: i)
            } else if c == cr {
                let next = scalars.index(after: i)
                if next < end && scalars[next] == lf { i = next }
                endRecord(); i = scalars.index(after: i)
            } else if c == lf {
                endRecord(); i = scalars.index(after: i)
            } else {
                field.unicodeScalars.append(c); i = scalars.index(after: i)
            }
        }
        // Flush the trailing field/record unless the text ended exactly on a newline.
        if !field.isEmpty || !record.isEmpty {
            endRecord()
        }
        return records
    }

    // MARK: - Export (NF-100, closes FB1-16)

    /// The ledger-export formats Ghawazi can write. CSV is round-trippable through this same importer;
    /// QIF is the de-facto interchange format other personal-finance tools read. Both are deterministic,
    /// offline, ASCII text — no network, no AI (mirrors the import contract).
    public enum ExportFormat: String, CaseIterable, Sendable, Identifiable {
        case csv, qif
        public var id: String { rawValue }
        /// File extension (no dot).
        public var fileExtension: String { rawValue }
        /// UTI / MIME hint for share sheets.
        public var contentType: String { self == .csv ? "text/csv" : "application/x-qif" }
    }

    /// Export `transactions` in `format`. CSV output is **round-trippable**: its header row uses names the
    /// importer's auto-mapper recognizes (`Date`, `Amount`, `Type`, `Currency`, `Merchant`, …) and amounts
    /// are the currency-scale `decimalString` (OMR keeps its 3 decimals), so feeding the result back into
    /// `makePreview` reproduces the same transactions. QIF emits one `!Type:Bank` section with signed
    /// amounts (debit negative, per the QIF convention) so other tools import direction correctly.
    ///
    /// Pure and deterministic: rows are emitted in the given order; pass pre-sorted input for a stable file.
    public enum ExportError: Error, LocalizedError {
        case unsupportedSettlementStatus
        public var errorDescription: String? {
            String(localized: "export.settlementUnsupported", defaultValue: "CSV and QIF cannot preserve unpaid or declined records. Use an encrypted Ghawazi backup.")
        }
    }

    public func exportText(_ transactions: [Transaction], format: ExportFormat = .csv) throws -> String {
        guard transactions.allSatisfy({ $0.status.affectsBalance }) else {
            throw ExportError.unsupportedSettlementStatus
        }
        switch format {
        case .csv: return exportCSV(transactions)
        case .qif: return exportQIF(transactions)
        }
    }

    /// UTF-8 bytes of `exportText`, for writing to a file / share sheet.
    public func exportData(_ transactions: [Transaction], format: ExportFormat = .csv) throws -> Data {
        Data(try exportText(transactions, format: format).utf8)
    }

    /// Column order for the round-trippable CSV. Header names are drawn from the importer's synonym sets
    /// so a re-import auto-maps every column without the column-mapping UI.
    static let exportCSVHeader = ["Date", "Amount", "Type", "Currency", "Merchant", "Reference", "Note"]

    /// PERF-221: export date formatters built ONCE, not per `exportCSV`/`exportQIF` call (a 1000-row export
    /// otherwise allocated a fresh `DateFormatter` each invocation). Read-only + UTC/POSIX, so sharing is safe.
    private static let csvExportFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()
    private static let qifExportFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        f.dateFormat = "MM/dd/yyyy"
        return f
    }()

    private func exportCSV(_ transactions: [Transaction]) -> String {
        // ISO-8601 to the second, UTC — the same instant the importer's default UTC date layouts read back,
        // so the round-trip preserves the dedupe timestamp exactly.
        let formatter = Self.csvExportFormatter

        var lines: [String] = [Self.exportCSVHeader.map(Self.csvField).joined(separator: ",")]
        lines.reserveCapacity(transactions.count + 1)
        for t in transactions {
            let row = [
                formatter.string(from: t.date),
                t.amount.decimalString,                         // currency-scale magnitude (round-trips)
                t.direction.rawValue,                           // "debit"/"credit" — importer parses both
                t.amount.currency.code,
                t.merchantName ?? "",
                t.hasParsedReference ? (t.reference ?? "") : "", // only emit a real bank reference
                t.note ?? ""
            ]
            lines.append(row.map(Self.csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\r\n") + "\r\n"   // RFC-4180 CRLF; importer accepts CRLF/LF/CR
    }

    /// Minimal RFC-4180 field quoting: wrap in quotes and double internal quotes when the field contains a
    /// comma, quote, or newline. Matches what `parseRecords` reads back.
    static func csvField(_ field: String) -> String {
        guard field.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return field }
        return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private func exportQIF(_ transactions: [Transaction]) -> String {
        // QIF dates are MM/DD/YYYY (Quicken's US default); amounts are signed (debit negative). One Bank
        // section; each record ends with a lone `^`.
        let formatter = Self.qifExportFormatter   // PERF-221: cached, not rebuilt per call

        var out = "!Type:Bank\n"
        // PERF-238: pre-size the buffer so a large export doesn't repeatedly reallocate `out` as it grows.
        // ~80 bytes/record covers the D/T/P/N/M lines and the trailing `^` for a typical row; a slight
        // over-estimate is harmless and cheaper than the reallocation churn of an unsized string.
        out.reserveCapacity(transactions.count * 80 + 16)
        // T1: QIF's "T" field is a single signed balance impact with no concept of an internal transfer.
        // Emitting a transfer here would either misclassify it as income (positive) on re-import or lose its
        // neutrality, so internal moves are excluded from QIF export entirely (they remain in the native CSV
        // export, which carries an explicit Type column that round-trips).
        for t in transactions where !t.isTransfer {
            out += "D" + formatter.string(from: t.date) + "\n"
            // Signed magnitude: prefix "-" for debits. decimalString never carries a sign (amount is positive).
            out += "T" + (t.isDebit ? "-" : "") + t.amount.decimalString + "\n"
            if let merchant = t.merchantName, !merchant.isEmpty { out += "P" + qifSanitize(merchant) + "\n" }
            if t.hasParsedReference, let ref = t.reference, !ref.isEmpty { out += "N" + qifSanitize(ref) + "\n" }
            if let note = t.note, !note.isEmpty { out += "M" + qifSanitize(note) + "\n" }
            out += "^\n"
        }
        return out
    }

    /// QIF is line-oriented with no field escaping, so strip embedded newlines (collapse to spaces) to keep
    /// each value on its own line. Leaves everything else verbatim.
    ///
    /// PERF-237: single pass over the scalars instead of three chained `replacingOccurrences` (each of which
    /// allocated a fresh string). A `\r\n` pair collapses to ONE space (not two) — matching the old chained
    /// behaviour where the `\r\n` replacement ran first.
    private func qifSanitize(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.unicodeScalars.count)
        var prevWasCR = false
        for scalar in s.unicodeScalars {
            switch scalar {
            case "\r":
                out.unicodeScalars.append(" ")
                prevWasCR = true
            case "\n":
                if !prevWasCR { out.unicodeScalars.append(" ") }   // collapse the CRLF pair to one space
                prevWasCR = false
            default:
                out.unicodeScalars.append(scalar)
                prevWasCR = false
            }
        }
        return out
    }
}

// MARK: - Public column-mapping types (the confirmation UI, v0.13.7)

/// A transaction-CSV column role the user (or auto-detection) assigns to a column — the public mirror of
/// the importer's internal roles, for the column-mapping confirmation UI.
public enum CSVColumnRole: String, CaseIterable, Sendable, Identifiable {
    case date, amount, debitAmount, creditAmount, direction, merchant, currency
    public var id: String { rawValue }

    /// Short user-facing label.
    public var label: String {
        switch self {
        case .date:         return "Date"
        case .amount:       return "Amount"
        case .debitAmount:  return "Debit amount"
        case .creditAmount: return "Credit amount"
        case .direction:    return "Type (debit/credit)"
        case .merchant:     return "Merchant"
        case .currency:     return "Currency"
        }
    }
}

/// The detected header names plus the role→column mapping, for the column-mapping confirmation UI. The
/// user edits `mapping` and passes it back via `CSVImporter.makePreview(csvText:account:layout:)`.
public struct CSVColumnLayout: Equatable, Sendable {
    public var headers: [String]
    public var mapping: [CSVColumnRole: Int]

    public init(headers: [String], mapping: [CSVColumnRole: Int]) {
        self.headers = headers
        self.mapping = mapping
    }

    /// The column index assigned to `role`, or `nil`.
    public func column(for role: CSVColumnRole) -> Int? { mapping[role] }

    /// Whether this mapping has the minimum to import: a date column and either a single amount column or
    /// a debit/credit two-column layout.
    public var isMappable: Bool {
        mapping[.date] != nil && (mapping[.amount] != nil || mapping[.debitAmount] != nil || mapping[.creditAmount] != nil)
    }

    /// Assign `role` to `column` (or clear it with `nil`); a column can hold at most one role, so any
    /// other role pointing at the same column is cleared.
    public mutating func assign(_ role: CSVColumnRole, to column: Int?) {
        if let column { for key in mapping.keys where mapping[key] == column { mapping[key] = nil } }
        mapping[role] = column
    }
}

// MARK: - Column mapping

/// Resolves which column holds each role, by header name (with synonyms) or by fixed position.
private struct ColumnMap {
    enum Role { case date, amount, debitAmount, creditAmount, direction, merchant, currency }

    var date: Int?
    var amount: Int?
    /// Two-money-column layout: separate debit and credit amount columns (YNAB Outflow/Inflow, bank
    /// Debit/Credit, MoneyWiz Withdrawal/Deposit). Exactly one carries a value per row.
    var debitAmount: Int?
    var creditAmount: Int?
    var direction: Int?
    var merchant: Int?
    var currency: Int?

    /// Positional fallback when the file has no header row.
    static let positional = ColumnMap(date: 0, amount: 1, direction: 2, merchant: 3, currency: nil)

    init(date: Int? = nil, amount: Int? = nil, debitAmount: Int? = nil, creditAmount: Int? = nil,
         direction: Int? = nil, merchant: Int? = nil, currency: Int? = nil) {
        self.date = date; self.amount = amount
        self.debitAmount = debitAmount; self.creditAmount = creditAmount
        self.direction = direction; self.merchant = merchant; self.currency = currency
    }

    /// Build from a user-confirmed public role→column mapping (the column-mapping UI).
    init(roles: [CSVColumnRole: Int]) {
        self.init(date: roles[.date], amount: roles[.amount], debitAmount: roles[.debitAmount],
                  creditAmount: roles[.creditAmount], direction: roles[.direction],
                  merchant: roles[.merchant], currency: roles[.currency])
    }

    /// The mapping as a public role→column dictionary (only the resolved roles), for the UI to display/edit.
    var asRoles: [CSVColumnRole: Int] {
        var roles: [CSVColumnRole: Int] = [:]
        if let date { roles[.date] = date }
        if let amount { roles[.amount] = amount }
        if let debitAmount { roles[.debitAmount] = debitAmount }
        if let creditAmount { roles[.creditAmount] = creditAmount }
        if let direction { roles[.direction] = direction }
        if let merchant { roles[.merchant] = merchant }
        if let currency { roles[.currency] = currency }
        return roles
    }

    /// Build from a header record by matching each cell against per-role synonym sets. First match
    /// per role wins, so a stray later column cannot override an earlier correct one. Debit/credit amount
    /// columns are matched before `direction` so a "Debit"/"Credit" header is read as a money column.
    init(header: [String]) {
        self.init()
        for (index, cell) in header.enumerated() {
            let key = cell.trimmed.lowercased()
            if date == nil, Self.dateNames.contains(key) { date = index }
            else if amount == nil, Self.amountNames.contains(key) { amount = index }
            else if debitAmount == nil, Self.debitAmountNames.contains(key) { debitAmount = index }
            else if creditAmount == nil, Self.creditAmountNames.contains(key) { creditAmount = index }
            else if direction == nil, Self.directionNames.contains(key) { direction = index }
            else if merchant == nil, Self.merchantNames.contains(key) { merchant = index }
            else if currency == nil, Self.currencyNames.contains(key) { currency = index }
        }
    }

    /// Trimmed value for a role, or `nil` when the role is unmapped or the row is short.
    func value(_ role: Role, in fields: [String]) -> String? {
        let index: Int?
        switch role {
        case .date: index = date
        case .amount: index = amount
        case .debitAmount: index = debitAmount
        case .creditAmount: index = creditAmount
        case .direction: index = direction
        case .merchant: index = merchant
        case .currency: index = currency
        }
        guard let index, index < fields.count else { return nil }
        return fields[index].trimmed
    }

    static let dateNames: Set<String> = [
        "date", "transaction date", "txn date", "trans date", "value date", "posting date",
        "datetime", "date/time", "time", "تاريخ", "التاريخ", "تاريخ العملية"
    ]
    static let amountNames: Set<String> = ["amount", "amt", "value", "المبلغ", "مبلغ"]
    static let debitAmountNames: Set<String> = [
        "debit", "withdrawal", "outflow", "debit amount", "amount out", "money out", "مدين", "سحب", "مسحوب"
    ]
    static let creditAmountNames: Set<String> = [
        "credit", "deposit", "inflow", "credit amount", "amount in", "money in", "دائن", "إيداع", "مودع"
    ]
    static let directionNames: Set<String> = [
        "direction", "type", "transaction type", "dr/cr", "cr/dr", "debit/credit", "نوع", "نوع العملية"
    ]
    static let merchantNames: Set<String> = [
        "merchant", "description", "details", "narration", "particulars", "payee", "beneficiary",
        "name", "البيان", "التاجر", "الوصف", "الجهة"
    ]
    static let currencyNames: Set<String> = ["currency", "ccy", "عملة", "العملة"]
}

// MARK: - Preview / summary value types

/// The outcome of classifying a CSV file: every data row tagged, ready for the confirm step.
public struct CSVImportPreview: Sendable, Equatable {

    /// What will happen to one source row.
    public enum Status: Sendable, Equatable {
        /// Will be imported on confirm.
        case valid
        /// Matches a row already accepted in this batch or already stored — skipped.
        case duplicate
        /// Could not be built; carries a short, user-facing reason.
        case invalid(String)
    }

    /// One classified source row, in file order. `transaction` is present only for `.valid` rows.
    public struct Row: Identifiable, Sendable, Equatable {
        public let id: Int            // 1-based data-row number, for display
        public let rawLine: String
        public let status: Status
        public let transaction: Transaction?
    }

    public let rows: [Row]

    /// SEC-203: `true` when the source file exceeded `CSVImporter.maxImportRecords` and the rows here
    /// are only the accepted prefix. The confirm UI should tell the user their file was cut off so a
    /// silent partial import is never mistaken for a complete one. Defaults to `false` for callers
    /// (and other importers) that don't cap.
    public let truncated: Bool

    public init(rows: [Row], truncated: Bool = false) {
        self.rows = rows
        self.truncated = truncated
    }

    /// The transactions `commit` will persist, in file order.
    public var transactionsToImport: [Transaction] {
        rows.compactMap { $0.status == .valid ? $0.transaction : nil }
    }

    public var validCount: Int { rows.filter { $0.status == .valid }.count }
    public var duplicateCount: Int { rows.filter { $0.status == .duplicate }.count }
    public var invalidCount: Int {
        rows.filter { if case .invalid = $0.status { return true } else { return false } }.count
    }
}

/// Result of `commit`, for the confirmation UI.
public struct CSVImportSummary: Sendable, Equatable {
    public let imported: Int
    public let skippedDuplicates: Int
    public let invalid: Int

    public init(imported: Int, skippedDuplicates: Int, invalid: Int) {
        self.imported = imported
        self.skippedDuplicates = skippedDuplicates
        self.invalid = invalid
    }
}

// MARK: - Small string helper

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
