// Task 72 — deterministic OFX / QIF importer for the "import from another app" migration wizard.
//
// Banks and finance apps (Quicken, GnuCash, Money, many online-banking portals) export statements as
// OFX (Open Financial Exchange — an SGML/XML dialect) or QIF (Quicken Interchange Format — a flat
// `!Type` record format). This importer turns either into previewable, de-duplicated `Transaction`s
// the migration wizard can show before committing — exactly like `CSVImporter`, and reusing its value
// types (`CSVImportPreview` / `CSVImportSummary`) so the preview/confirm UI is shared.
//
// DESIGN — same discipline as `CSVImporter`:
//   • Pure, offline, deterministic. No network, no AI, no Apple-UI dependency. It is "bulk manual
//     entry from a file": rows arrive already structured, so they bypass the SMS `ParsingEngine`,
//     build `Transaction`s directly against the money invariants, and write at `.high` confidence.
//   • Preview then confirm: `makePreview` classifies every record (valid / duplicate / invalid) without
//     writing; `commit` (inherited from the shared summary type) persists only the accepted rows.
//   • Money stays integer minor units. OMR is 3-decimal — the amount is parsed with the account's
//     `minorUnitScale`, never an assumed 2, reusing the same currency-aware decimal handling as CSV.
//   • Dedupe uses the SAME content signature as `CSVImporter` (account + amount + currency + direction +
//     epoch-second + merchant), so an OFX import dedupes against an earlier CSV import of the same data.
import Foundation

/// The two structured statement formats this importer understands.
public enum StatementFormat: String, CaseIterable, Sendable, Identifiable {
    case ofx
    case qif

    public var id: String { rawValue }

    /// Display label (English fallback; the UI shows a localized string by key).
    public var label: String {
        switch self {
        case .ofx: return "OFX"
        case .qif: return "QIF"
        }
    }

    /// File extensions commonly used for the format (lowercased, no dot).
    public var fileExtensions: [String] {
        switch self {
        case .ofx: return ["ofx", "qfx"]
        case .qif: return ["qif"]
        }
    }

    /// Best-effort detection from the raw text: an OFX header / `<OFX>` tag, or a QIF `!Type:` line.
    /// Returns `nil` when neither signature is present.
    public static func detect(in text: String) -> StatementFormat? {
        let head = text.prefix(4096).uppercased()
        if head.contains("<OFX>") || head.contains("OFXHEADER") || head.contains("<STMTTRN>") {
            return .ofx
        }
        // QIF records begin with a `!Type:` directive on its own line.
        if head.contains("!TYPE:") { return .qif }
        return nil
    }
}

/// Turns an OFX or QIF statement into a previewable, de-duplicated set of `Transaction`s. Mirrors
/// `CSVImporter`: same preview value types, same money discipline, same dedupe philosophy.
public struct OFXQIFImporter {

    public struct Configuration: Sendable {
        /// Time zone that date-only records are anchored to. **Defaults to UTC** (ACC-21) so the same
        /// file yields the same absolute `Date` — and the same dedupe signature — regardless of the
        /// device timezone or travel.
        public var dateTimeZone: TimeZone

        public init(dateTimeZone: TimeZone = TimeZone(identifier: "UTC") ?? .gmt) {
            self.dateTimeZone = dateTimeZone
        }
    }

    /// Raised when a file cannot be structured at all (a single bad record is reported per-row instead).
    public enum ImportError: Error, Equatable {
        /// No transaction records were found in the file.
        case noTransactions
        /// The text is neither recognizable OFX nor QIF.
        case unrecognizedFormat
    }

    private let configuration: Configuration

    /// PE-030: the 11 date layouts compiled into `DateFormatter`s **once**, in `init`, keyed on the
    /// configured zone — mirroring `CSVImporter`, which caches in its own `init`. `parseDate` previously
    /// called `Self.dateFormatters(zone:)` per row, so a 1,000-row import allocated ~11,000 formatters
    /// (and the locale/zone churn underneath). Caching makes a big batch import allocate the 11 once.
    /// `DateFormatter` is reference-typed, so this array is shared across the value copies the off-main
    /// preview makes; that's safe here because every read is `formatter.date(from:)` (no mutation of the
    /// formatter), all within a single detached parse — there is no concurrent use of the same instance.
    private let cachedDateFormatters: [DateFormatter]

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
        self.cachedDateFormatters = Self.dateFormatters(zone: configuration.dateTimeZone)
    }

    // MARK: - Off-main preview (PERF-18, mirrors CSVImporter)

    /// Run the CPU-bound parse off the main actor and return the preview. The parse is reconstructed
    /// from the `Sendable` `Configuration` inside the task so no non-`Sendable` state crosses the hop.
    public func makePreviewOffMain(
        text: String,
        format: StatementFormat,
        account: Account,
        existing: [Transaction] = []
    ) async throws -> CSVImportPreview {
        let configuration = self.configuration
        return try await Task.detached(priority: .userInitiated) {
            try OFXQIFImporter(configuration: configuration)
                .makePreview(text: text, format: format, account: account, existing: existing)
        }.value
    }

    // MARK: - Preview

    /// Classify every record in `text` (parsed per `format`) without writing anything. All rows post to
    /// `account`, which supplies the account id and default currency. `existing` seeds dedupe (pass `[]`
    /// to dedupe only within the file). Auto-detects the format when `format` is `nil`.
    public func makePreview(
        text: String,
        format: StatementFormat? = nil,
        account: Account,
        existing: [Transaction] = []
    ) throws -> CSVImportPreview {
        let resolved = format ?? StatementFormat.detect(in: text)
        guard let resolved else { throw ImportError.unrecognizedFormat }

        let records: [ParsedRecord]
        switch resolved {
        case .ofx: records = Self.parseOFX(text)
        case .qif: records = Self.parseQIF(text)
        }
        guard !records.isEmpty else { throw ImportError.noTransactions }

        return classify(records, account: account, existing: existing)
    }

    // MARK: - Classification (shared by OFX + QIF)

    private func classify(
        _ records: [ParsedRecord],
        account: Account,
        existing: [Transaction]
    ) -> CSVImportPreview {
        var seen = Set(existing.map(CSVImporter.signature(for:)))
        var rows: [CSVImportPreview.Row] = []
        for (offset, record) in records.enumerated() {
            let lineNumber = offset + 1
            let raw = record.rawLine
            switch build(record, account: account) {
            case .failure(let reason):
                rows.append(.init(id: lineNumber, rawLine: raw, status: .invalid(reason), transaction: nil))
            case .success(let transaction):
                let sig = CSVImporter.signature(for: transaction)
                if seen.contains(sig) {
                    rows.append(.init(id: lineNumber, rawLine: raw, status: .duplicate, transaction: nil))
                } else {
                    seen.insert(sig)
                    rows.append(.init(id: lineNumber, rawLine: raw, status: .valid, transaction: transaction))
                }
            }
        }
        return CSVImportPreview(rows: rows)
    }

    // MARK: - Record → Transaction

    enum RowBuild {
        case success(Transaction)
        case failure(String)
    }

    /// Build one `Transaction` from a parsed record, or a human-readable reason it failed. Same money
    /// rule as `CSVImporter`/manual entry: amount stored as **positive** minor units, `direction`
    /// carries the sign; a zero/empty amount is rejected rather than silently posted.
    private func build(_ record: ParsedRecord, account: Account) -> RowBuild {
        guard let dateString = record.date, !dateString.isEmpty else {
            return .failure("Missing date.")
        }
        guard let date = parseDate(dateString) else {
            return .failure("Unrecognized date \"\(dateString)\".")
        }
        // MA-10: an OFX record can declare its own currency (<CURRENCY>/<ORIGCURRENCY> → <CURSYM>).
        // A record priced in another currency must never silently post at the ACCOUNT's currency and
        // scale (USD 25.99 imported as OMR 25.990 at high confidence). Mirror CSV's ACC-18 rule
        // (`CSVImporter.resolveRowCurrency`): the declared code must match the account by code AND by
        // minor-unit scale; otherwise the record is rejected per-row and surfaces as invalid in the
        // preview (with its raw line), so the user sees exactly which rows were skipped and why.
        if let rawCode = record.currencyCode {
            let code = rawCode.trimmingCharacters(in: .whitespaces).uppercased()
            if !code.isEmpty {
                let recordCurrency = Currency(code: code)
                guard recordCurrency.code == account.currency.code else {
                    return .failure(String(format: String(localized: "import.recordCurrencyMismatch",
                        defaultValue: "Record currency %@ doesn't match account currency %@."),
                        recordCurrency.code, account.currency.code))
                }
                guard recordCurrency.minorUnitScale == account.currency.minorUnitScale else {
                    return .failure(String(format: String(localized: "import.recordCurrencyScaleMismatch",
                        defaultValue: "Record currency %@ has an unexpected decimal scale; cannot import safely."),
                        recordCurrency.code))
                }
            }
        }
        guard let amountString = record.amount, !amountString.isEmpty else {
            return .failure("Missing amount.")
        }
        // OFX/QIF carry a SIGNED amount: a negative value is money out (debit). Reuse the CSV currency-
        // aware decimal handling so a 3-decimal OMR value never collapses to 2 decimals (ACC-07/ACC-18).
        guard let normalized = CSVImporter.normalizedAmount(amountString, maxFractionDigits: account.currency.minorUnitScale) else {
            return .failure("Invalid amount \"\(amountString)\".")
        }

        let direction: TransactionDirection = normalized.negative ? .debit : .credit
        let money: Money
        do {
            money = try Money(decimalString: normalized.magnitude, currency: account.currency)
        } catch {
            return .failure("Invalid amount \"\(amountString)\".")
        }
        guard money.amountMinor > 0 else {
            return .failure("Amount must be greater than zero.")
        }

        let merchant = record.merchant.flatMap { $0.isEmpty ? nil : $0 }
        return .success(Transaction(
            accountId: account.id,
            amount: money,
            direction: direction,
            date: date,
            merchantName: merchant,
            confidence: .high   // structured file data, like CSV/manual entry
        ))
    }

    // MARK: - Date parsing

    /// Accepted layouts across OFX (`yyyyMMdd…`) and QIF (`MM/dd'yy`, `dd/MM/yyyy`, etc.), tried in
    /// order, first match wins. Fixed `en_US_POSIX` + the configured zone (UTC by default) so parsing is
    /// deterministic across devices/timezones.
    private func parseDate(_ raw: String) -> Date? {
        // OFX timestamps may carry a bracketed GMT offset: `20260601233000[-4:GST]`. The bare timestamp is
        // LOCAL wall-clock at that offset — not UTC — so for near-midnight times the offset shifts the day
        // (RPT-17). Split off the bracket, parse the bare timestamp against the config zone, then correct
        // the absolute instant by the parsed offset. When no bracket is present, the timestamp is anchored
        // to the config zone as before.
        let bracket = raw.firstIndex(of: "[")
        let trimmed = String(bracket.map { raw[raw.startIndex..<$0] } ?? Substring(raw))
            .trimmingCharacters(in: .whitespaces)
        let offsetSeconds: TimeInterval? = bracket.map { Self.ofxOffsetSeconds(String(raw[$0...])) } ?? nil
        // PE-030: iterate the formatters built once in `init` instead of rebuilding 11 per row.
        for formatter in cachedDateFormatters {
            if let date = formatter.date(from: trimmed) {
                // The formatter read the wall-clock as if it were in the config (UTC) zone. If the record
                // declared its own offset, subtract it to recover the true UTC instant: UTC = local − offset.
                if let offsetSeconds {
                    return date.addingTimeInterval(-offsetSeconds)
                }
                return date
            }
        }
        return nil
    }

    /// Parse the seconds of the OFX bracketed GMT offset `[±h(.h)?(:TZ)?]` (e.g. `[-4:GST]`, `[0:GMT]`).
    /// Returns the offset in seconds (local = UTC + offset), or `nil` when the bracket has no numeric
    /// offset (a bare `[TZ]` name), in which case the caller keeps the config-zone anchor. The offset is
    /// read as decimal hours; this corrects the day-boundary shift (RPT-17) for the integer-hour offsets
    /// that dominate real statements.
    static func ofxOffsetSeconds(_ bracket: String) -> TimeInterval? {
        // Strip the surrounding brackets and take the part before an optional `:TZ` suffix.
        let inner = bracket
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            .split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        guard let inner, !inner.isEmpty else { return nil }
        guard let hours = Double(inner) else { return nil }
        return hours * 3600
    }

    private static func dateFormatters(zone: TimeZone) -> [DateFormatter] {
        Self.dateFormats.map { format in
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = format
            return f
        }
    }

    static let dateFormats: [String] = [
        // OFX (DTPOSTED): YYYYMMDDHHMMSS, YYYYMMDDHHMM, YYYYMMDD.
        "yyyyMMddHHmmss", "yyyyMMddHHmm", "yyyyMMdd",
        // QIF: M/d/yy, MM/dd/yyyy, dd/MM/yyyy, and ISO as a courtesy.
        "M/d/yy", "MM/dd/yy", "M/d/yyyy", "MM/dd/yyyy",
        "d/M/yy", "dd/MM/yy", "d/M/yyyy", "dd/MM/yyyy",
        "yyyy-MM-dd"
    ]

    // MARK: - Parsed record (intermediate)

    /// One transaction extracted from the file, pre-`Transaction`-build. Strings are raw cell values;
    /// the build step validates/normalizes them. `rawLine` is shown in the preview for traceability.
    struct ParsedRecord: Equatable {
        var date: String?
        var amount: String?
        var merchant: String?
        /// MA-10: the record's own declared ISO currency code (OFX `<CURSYM>` inside `<CURRENCY>`/
        /// `<ORIGCURRENCY>`, or a bare `<CURRENCY>USD`), when present. QIF has no currency field → nil.
        var currencyCode: String? = nil
        var rawLine: String
    }

    // MARK: - OFX parsing

    /// PERF-222: the single case-insensitive SGML tag scan the OFX reader is built on. Both `parseOFX`
    /// (block delimiting) and `ofxValue` (tag/value extraction) locate a tag by scanning the ORIGINAL
    /// string case-insensitively from `start` — factored here so the deterministic SGML-ish tokenizing
    /// lives in exactly one place. Byte-identical to the inline `range(of:options:.caseInsensitive,range:)`
    /// calls it replaces (no `uppercased()` copy, so indices stay valid for non-ASCII payload text); it
    /// is a thin wrapper, so the dialect handling and the RPT-20 required-field guard are unchanged.
    private static func scanTag(_ tag: String, in source: String, from start: String.Index) -> Range<String.Index>? {
        source.range(of: tag, options: .caseInsensitive, range: start..<source.endIndex)
    }

    /// Extract `<STMTTRN>` blocks from OFX text. OFX is SGML-ish: tags may be unclosed (`<DTPOSTED>val`
    /// with a newline) in v1, or properly closed XML in v2. We read the value as everything after the
    /// tag up to the next `<` or end-of-line — which works for both dialects without a full XML parser.
    static func parseOFX(_ text: String) -> [ParsedRecord] {
        var records: [ParsedRecord] = []
        // Split into <STMTTRN>…</STMTTRN> blocks. The closing tag is optional in v1, so we also break on
        // the next opening <STMTTRN>. All searches go through `scanTag` (case-insensitive on the ORIGINAL
        // string, no `uppercased()` copy), so indices stay valid even for non-ASCII payee text where
        // casing could change string length.
        var searchStart = text.startIndex
        while let open = scanTag("<STMTTRN>", in: text, from: searchStart) {
            let afterOpen = open.upperBound
            let close = scanTag("</STMTTRN>", in: text, from: afterOpen)
            let nextOpen = scanTag("<STMTTRN>", in: text, from: afterOpen)
            let blockEnd = [close?.lowerBound, nextOpen?.lowerBound].compactMap { $0 }.min() ?? text.endIndex
            let block = String(text[afterOpen..<blockEnd])

            let date = ofxValue("DTPOSTED", in: block) ?? ofxValue("DTUSER", in: block)
            let amount = ofxValue("TRNAMT", in: block)
            // Merchant: NAME is the canonical payee; fall back to PAYEE/MEMO.
            let merchant = ofxValue("NAME", in: block) ?? ofxValue("PAYEE", in: block) ?? ofxValue("MEMO", in: block)
            // MA-10: per-record currency. The spec nests <CURSYM> inside a <CURRENCY> or <ORIGCURRENCY>
            // aggregate; some exporters write a bare `<CURRENCY>USD`. `ofxValue` finds <CURSYM> wherever
            // it sits in the block; for a proper aggregate the bare <CURRENCY> read yields nothing (the
            // next char is `<`), so the fallback only fires for the sloppy single-tag form.
            let currencyCode = ofxValue("CURSYM", in: block) ?? ofxValue("CURRENCY", in: block)
            // RPT-20: a well-formed transaction carries BOTH a date and an amount. When the closing tag and
            // the next `<STMTTRN>` are both absent, `blockEnd` runs to end-of-document and this block could
            // swallow trailing content; skipping a block that lacks either required field avoids emitting a
            // merged/garbage record (the build step would reject it anyway, but this keeps it out of the
            // preview instead of surfacing a confusing invalid row).
            if date != nil || amount != nil {
                records.append(ParsedRecord(
                    date: date, amount: amount, merchant: merchant, currencyCode: currencyCode,
                    rawLine: block.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                ))
            }
            searchStart = nextOpen?.lowerBound ?? text.endIndex
        }
        return records
    }

    /// The value of an OFX tag inside a block. Case-insensitive tag match (on the original string, so
    /// indices stay valid); handles both unclosed (v1) and closed (v2) tags.
    ///
    /// RPT-20: when a matching `</TAG>` closing tag is present (OFX v2, or a v1 file that happens to close
    /// this tag), read the exact span between the tags so a value containing a stray `<` is not truncated.
    /// Only for genuinely unclosed v1 tags do we fall back to the "up to the next `<` or line break" scan.
    static func ofxValue(_ tag: String, in block: String) -> String? {
        guard let open = scanTag("<\(tag)>", in: block, from: block.startIndex) else { return nil }
        // Prefer the closed-tag span when a matching close exists after this open.
        if let close = scanTag("</\(tag)>", in: block, from: open.upperBound) {
            let inner = block[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return inner.isEmpty ? nil : decodeXMLEntities(inner)
        }
        // Unclosed v1 tag: value is everything up to the next `<` or line break.
        var value = ""
        var idx = open.upperBound
        while idx < block.endIndex {
            let ch = block[idx]
            if ch == "<" || ch == "\n" || ch == "\r" { break }
            value.append(ch)
            idx = block.index(after: idx)
        }
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : decodeXMLEntities(trimmed)
    }

    /// Decode the five predefined XML entities OFX v2 may carry. (No other entities appear in statement
    /// payee/memo fields in practice.) Single left-to-right pass: at each `&` we match a known entity and
    /// emit its replacement, otherwise the character is copied verbatim. This avoids five full-string scans
    /// and, unlike chained replacements, will not re-decode an entity produced by an earlier replacement
    /// (`&amp;lt;` stays `&lt;` rather than collapsing to `<`).
    static func decodeXMLEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var result = ""
        result.reserveCapacity(s.count)
        var idx = s.startIndex
        while idx < s.endIndex {
            if s[idx] == "&" {
                if let match = s.range(of: "&amp;", range: idx..<s.endIndex), match.lowerBound == idx {
                    result.append("&"); idx = match.upperBound; continue
                }
                if let match = s.range(of: "&lt;", range: idx..<s.endIndex), match.lowerBound == idx {
                    result.append("<"); idx = match.upperBound; continue
                }
                if let match = s.range(of: "&gt;", range: idx..<s.endIndex), match.lowerBound == idx {
                    result.append(">"); idx = match.upperBound; continue
                }
                if let match = s.range(of: "&quot;", range: idx..<s.endIndex), match.lowerBound == idx {
                    result.append("\""); idx = match.upperBound; continue
                }
                if let match = s.range(of: "&apos;", range: idx..<s.endIndex), match.lowerBound == idx {
                    result.append("'"); idx = match.upperBound; continue
                }
            }
            result.append(s[idx])
            idx = s.index(after: idx)
        }
        return result
    }

    // MARK: - QIF parsing

    /// Parse QIF: a `!Type:` directive then transaction records separated by a `^` line. Each line is a
    /// single-letter field code: `D` date, `T`/`U` amount, `P` payee, `M` memo, `N` number, etc. We read
    /// the fields we map to a `Transaction` and ignore the rest (splits, categories, cleared status).
    static func parseQIF(_ text: String) -> [ParsedRecord] {
        var records: [ParsedRecord] = []
        var current = ParsedRecord(date: nil, amount: nil, merchant: nil, rawLine: "")
        var currentLines: [String] = []
        var sawAnyField = false

        func flush() {
            if sawAnyField {
                current.rawLine = currentLines.joined(separator: " ").trimmingCharacters(in: .whitespaces)
                records.append(current)
            }
            current = ParsedRecord(date: nil, amount: nil, merchant: nil, rawLine: "")
            currentLines = []
            sawAnyField = false
        }

        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("!") { continue }                  // type directive — ignore (we map any type)
            if line == "^" { flush(); continue }                 // end of record
            guard let code = line.first else { continue }
            let value = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            currentLines.append(line)
            switch code {
            case "D": current.date = normalizeQIFDate(value); sawAnyField = true
            case "T", "U": if current.amount == nil { current.amount = value }; sawAnyField = true   // T canonical; U is a Quicken alias
            case "P": current.merchant = value; sawAnyField = true
            case "M": if current.merchant == nil || current.merchant?.isEmpty == true { current.merchant = value }; sawAnyField = true
            default: break   // N (number), L (category), C (cleared), splits (S/E/$), A (address) — ignored
            }
        }
        flush()   // trailing record with no closing ^
        return records
    }

    /// Normalize QIF's idiosyncratic date punctuation so `parseDate`'s formats can read it. QIF uses `'`
    /// for the century separator (`6/1'26`) and `.` for European `dd.MM.yyyy`.
    ///
    /// RPT-19: an already-ISO `yyyy-MM-dd` value must be left untouched (the dash-form the formatter
    /// wants), and European `dd.MM.yyyy` must map to the UNAMBIGUOUS `yyyy-MM-dd` rather than a slash form
    /// that the ambiguous `M/d/yy`-first formatter order would misread as month-first.
    static func normalizeQIFDate(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        // Already-ISO (contains a dash): keep as-is — do not touch dashes.
        if s.contains("-") { return s.replacingOccurrences(of: " ", with: "") }
        // European dot form `d.M.yyyy` / `dd.MM.yyyy` → unambiguous `yyyy-MM-dd`.
        if s.contains(".") {
            let parts = s.replacingOccurrences(of: " ", with: "").split(separator: ".", omittingEmptySubsequences: false)
            if parts.count == 3,
               let day = Int(parts[0]), let month = Int(parts[1]), let year = Int(parts[2]),
               parts[2].count == 4, (1...31).contains(day), (1...12).contains(month) {
                return String(format: "%04d-%02d-%02d", year, month, day)
            }
            // Fall through: an unexpected dot form — map dots to slashes so a slash format can still try.
            return s.replacingOccurrences(of: ".", with: "/").replacingOccurrences(of: " ", with: "")
        }
        // Slash/apostrophe forms: `'` is the century separator → slash.
        return s.replacingOccurrences(of: "'", with: "/").replacingOccurrences(of: " ", with: "")
    }
}
