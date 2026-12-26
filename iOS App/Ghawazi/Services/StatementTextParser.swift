// Deterministic statement-row parser — extracts candidate transaction rows from OCR'd statement pages.
//
// PRODUCT RULES honoured here:
//   - Deterministic + offline: no AI, no network. A lightweight per-line date+amount+description
//     heuristic, plus an attempt to run promising lines through the shipped bank templates
//     (`GuidedFirstParse`) so a line that happens to look like a bank alert gets the precise extractor.
//   - Money is integer minor units + currency; OMR is 3-decimal — all amounts go through `Money.parse`
//     via `TemplateRegex`, never a 2-decimal assumption.
//   - Statement OCR is best-effort and fuzzy, so **every** extracted candidate is low confidence and must
//     land in the review queue. Nothing is auto-accepted at high confidence.
import Foundation

/// One candidate transaction row lifted from a statement line. `merchant`/`direction` are best-effort; the
/// user confirms in review. Carries the source line for the review detail and dedup.
public struct StatementCandidate: Sendable, Equatable {
    public let amount: Money
    public let direction: TransactionDirection
    public let date: Date?
    public let valueDate: Date?
    let canImport: Bool
    public let merchant: String?
    public let rawLine: String

    public init(amount: Money, direction: TransactionDirection, date: Date?, merchant: String?, rawLine: String,
                valueDate: Date? = nil, canImport: Bool = true) {
        self.amount = amount
        self.direction = direction
        self.date = date
        self.valueDate = valueDate
        self.canImport = canImport
        self.merchant = merchant
        self.rawLine = rawLine
    }
}

/// Deterministic extraction of statement rows from OCR lines. Stateless namespace; pure + testable.
public enum StatementTextParser {

    /// A leading date token typical of a statement row (`03/06/2025`, `2025-06-03`, `03 Jun 2025`).
    static let rowDatePattern =
        #"(\d{1,2}[\/\-\.]\d{1,2}[\/\-\.]\d{2,4}|\d{4}[\/\-]\d{1,2}[\/\-]\d{1,2}|\d{1,2}\s+[A-Za-z]{3,9}\.?\s+\d{2,4})"#

    /// Row date formats (strict, Asia/Muscat) — the common statement layouts.
    static let dateFormats = [
        "dd/MM/yyyy", "dd-MM-yyyy", "dd.MM.yyyy",
        "MM/dd/yyyy", "yyyy-MM-dd", "yyyy/MM/dd",
        "dd MMM yyyy", "d MMM yyyy", "dd MMMM yyyy"
    ]

    /// A currency amount on a statement line (optional marker + shared amount body). Group 1 = numeric body.
    static let amountPattern = #"(?:OMR|RO\.?|R\.?O\.?|ر\.?ع\.?|USD|AED|SAR|QAR|BHD|KWD|EUR|GBP|\$|£|€)?\s*"# + TemplateRegex.amountBody

    /// Keywords marking a debit (money out) vs credit (money in), EN + Arabic MSA. Used only to *guess*
    /// direction for the review row; absence defaults to debit (most statement rows are spending).
    static let creditKeywords = ["credit", "deposit", "cr ", " cr", "إيداع", "دائن", "اضافة", "إضافة"]
    static let debitKeywords  = ["debit", "withdrawal", "purchase", "dr ", " dr", "سحب", "مدين", "شراء", "خصم"]

    /// The keyword lists put through the SAME normalizer as the text they are matched against.
    ///
    /// `guessDirection` folds the line (أ/إ/آ → ا, harakāt and tatweel dropped) but used to compare it
    /// against the RAW lists, so any keyword written with a hamza could never match — "إيداع", the
    /// ordinary MSA word for a deposit, folds to "ايداع" in the text and silently missed. A salary credit
    /// on an Omani statement was therefore booked as a DEBIT, inverting the sign on the largest row of
    /// the month. Folding both sides removes the whole class: the lists above can be written in natural
    /// spelling without anyone maintaining variant forms by hand.
    static let creditKeywordsFolded = creditKeywords.map { TemplateRegex.foldArabicForMatch($0).lowercased() }
    static let debitKeywordsFolded  = debitKeywords.map { TemplateRegex.foldArabicForMatch($0).lowercased() }

    /// Parse OCR'd statement lines into low-confidence candidate rows.
    ///
    /// For each row we first try the shipped deterministic bank templates (a statement row that reads like
    /// a bank alert gets the precise extractor); if that misses, we fall back to the lightweight
    /// date+amount+description heuristic. A row with no currency amount is skipped. Returns candidates in
    /// page/reading order.
    ///
    /// Note the input is regrouped into VISUAL ROWS first (see `rowTexts`). Vision emits one observation
    /// per text block, and a statement's widely-spaced columns are separate blocks — so a real statement
    /// arrives as fragments ("03/06/2025", "CARREFOUR", "12.500"), not as whole rows.
    public static func parse(lines: [OCRLine]) -> [StatementCandidate] {
        var out: [StatementCandidate] = []
        for text in rowTexts(from: lines) {
            guard text.count >= 3 else { continue }
            if let viaTemplate = candidateFromTemplate(text) {
                out.append(viaTemplate)
                continue
            }
            if let heuristic = candidateFromHeuristic(text) {
                out.append(heuristic)
            }
        }
        return out
    }

    // MARK: - Column reassembly

    /// Rebuild whole statement rows from OCR fragments, using the geometry Vision already gives us.
    ///
    /// WHY THIS EXISTS: a bank statement is a TABLE. Vision returns one observation per text block, and
    /// columns separated by wide gaps come back as separate observations — so `lines` is typically
    /// ["03/06/2025", "CARREFOUR", "12.500", "04/06/2025", "SALARY CREDIT", "1,200.000"], not one string
    /// per transaction. Parsing those fragments individually is quietly catastrophic: the amount fragment
    /// carries no date and no description, and `guessDirection` sees no keyword, so EVERY row — including
    /// salary credits — defaults to `.debit`, inverting the sign on the biggest rows of the month.
    ///
    /// Grouping is by vertical overlap rather than an absolute tolerance, so it holds regardless of page
    /// size, font size, or DPI: two fragments belong to the same row when their vertical spans overlap by
    /// more than half the shorter fragment's height. Within a row, fragments are joined in ascending `minX`
    /// (visual left-to-right). Order only affects the description text — the date, amount, and direction
    /// are matched anywhere in the row — so an RTL statement still parses correctly.
    static func rowTexts(from lines: [OCRLine]) -> [String] {
        visualRows(from: lines).map { row in
            row.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                .joined(separator: "  ")
        }
    }

    fileprivate static func visualRows(from lines: [OCRLine]) -> [[OCRLine]] {
        let sorted = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var rows: [[OCRLine]] = []
        for line in sorted {
            if let idx = rows.indices.last, let last = rows[idx].last, sameRow(last, line) {
                rows[idx].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.map { $0.sorted { $0.boundingBox.minX < $1.boundingBox.minX } }
    }

    /// Whether two fragments sit on the same visual row: their vertical spans overlap by more than half
    /// the shorter one's height. Relative by construction, so it needs no page-size assumption.
    static func sameRow(_ a: OCRLine, _ b: OCRLine) -> Bool {
        let aBox = a.boundingBox, bBox = b.boundingBox
        let overlap = min(aBox.maxY, bBox.maxY) - max(aBox.minY, bBox.minY)
        guard overlap > 0 else { return false }
        let shorter = min(aBox.height, bBox.height)
        guard shorter > 0 else { return false }
        return overlap > shorter * 0.5
    }

    // MARK: - Template-assisted extraction

    /// Try the shipped deterministic templates (via `GuidedFirstParse`) on a single line. We only accept a
    /// template result that produced an amount; direction/date/merchant are taken when present. This lets a
    /// statement line that mirrors an SMS alert reuse the precise bank extractor instead of the heuristic.
    static func candidateFromTemplate(_ line: String) -> StatementCandidate? {
        guard case let .parsed(fields) = GuidedFirstParse.parse(line) else { return nil }
        // GuidedFirstParse returns display fields, not the raw ParseResult, so re-derive the structured
        // amount deterministically from the same line for storage (the display already proved it parsed).
        let currency = TemplateRegex.detectCurrency(in: line)
        guard let amount = firstAmount(in: line, currency: currency) else { return nil }
        let direction = guessDirection(in: line)
        let date = firstDate(in: line)
        // Merchant: the template's merchant field if it surfaced one, else the heuristic description.
        // SEC-209: the template merchant is OCR-derived free text — sandbox it (strip control/bidi-spoof
        // controls) before it reaches storage/display, exactly as the heuristic description is sanitized.
        let templateMerchant = fields.first(where: { $0.label.lowercased().contains("merchant") })?.value
        let merchant = sanitizedMerchant(templateMerchant) ?? description(from: line)
        return StatementCandidate(amount: amount, direction: direction, date: date,
                                  merchant: merchant, rawLine: line)
    }

    // MARK: - Heuristic extraction

    /// Lightweight per-line row: needs at least a currency amount; pulls a leading date and a description
    /// (the text with the date + amount tokens stripped). Direction guessed from keywords (default debit).
    static func candidateFromHeuristic(_ line: String) -> StatementCandidate? {
        let currency = TemplateRegex.detectCurrency(in: line)
        guard let amount = firstAmount(in: line, currency: currency) else { return nil }
        let date = firstDate(in: line)
        let direction = guessDirection(in: line)
        let merchant = description(from: line)
        return StatementCandidate(amount: amount, direction: direction, date: date,
                                  merchant: merchant, rawLine: line)
    }

    // MARK: - Field helpers

    /// First valid `Money` on the line (statement rows usually print the transaction amount first, before
    /// a running balance). Parsed via the shared money helper so OMR's 3-decimal scale applies.
    ///
    /// MA-03: the leading/embedded row date is blanked first — `amountPattern`'s currency marker is
    /// optional, so an unblanked date fragment ("03/06/2025 LULU 12.500" → "03", "06", "2025") could
    /// otherwise be read as the amount before the real figure is reached. A candidate is also required
    /// to carry either an explicit currency marker or a decimal fraction; a bare currency-less whole
    /// number is not trusted as a statement amount.
    static func firstAmount(in text: String, currency: Currency) -> Money? {
        let dateBlanked = blankRowDates(text)
        for raw in TemplateRegex.allMatches(in: dateBlanked, pattern: amountPattern) {
            guard let body = TemplateRegex.firstGroup(in: raw, pattern: amountPattern) else { continue }
            guard hasCurrencyMarkerOrFraction(raw) else { continue }
            let cleaned = body.replacingOccurrences(of: ",", with: "")
            if let money = try? Money(decimalString: cleaned, currency: currency) { return money }
        }
        return nil
    }

    /// MA-03: blank a leading/embedded statement-row date token so it can never seed a bare-integer
    /// amount candidate ahead of the real figure.
    static func blankRowDates(_ text: String) -> String {
        text.replacingOccurrences(of: rowDatePattern, with: " ", options: .regularExpression)
    }

    /// MA-03: the currency-marker alternation from `amountPattern`, used standalone to test whether a
    /// captured candidate carries an explicit marker.
    private static let currencyMarkerPattern =
        #"(?:OMR|RO\.?|R\.?O\.?|ر\.?ع\.?|USD|AED|SAR|QAR|BHD|KWD|EUR|GBP|\$|£|€)"#

    /// MA-03/MA-04: true when `raw` (one `amountPattern` match) carries either an explicit currency
    /// marker or a decimal fraction — the minimum evidence for trusting a bare number as a real amount
    /// rather than a stray reference/page/date figure the date-blanking above didn't catch.
    static func hasCurrencyMarkerOrFraction(_ raw: String) -> Bool {
        TemplateRegex.contains(raw, pattern: currencyMarkerPattern) || raw.contains(".")
    }

    /// First parseable leading/embedded date on the line, or nil.
    static func firstDate(in text: String) -> Date? {
        TemplateRegex.date(in: text, patterns: [rowDatePattern], formats: dateFormats)
    }

    /// Guess direction from EN/Arabic keywords; default `.debit` (statement rows are mostly spending).
    static func guessDirection(in text: String) -> TransactionDirection {
        let folded = " " + TemplateRegex.foldArabicForMatch(text).lowercased() + " "
        if creditKeywordsFolded.contains(where: { folded.contains($0) }) { return .credit }
        if debitKeywordsFolded.contains(where: { folded.contains($0) }) { return .debit }
        return .debit
    }

    /// Description = the line with the leading date and the currency-amount tokens removed, trimmed and
    /// length-bounded. Empty → nil (the review row will just show the amount/date).
    static func description(from line: String) -> String? {
        var text = line
        for token in TemplateRegex.allMatches(in: line, pattern: rowDatePattern) {
            text = text.replacingOccurrences(of: token, with: " ")
        }
        for token in TemplateRegex.allMatches(in: line, pattern: amountPattern) {
            text = text.replacingOccurrences(of: token, with: " ")
        }
        // SEC-209: strip control / bidi-spoof controls from the OCR-derived text BEFORE collapsing
        // whitespace, so a document can't smuggle invisible controls into the stored/displayed merchant.
        let cleaned = sanitizeOCRText(text)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 2, cleaned.count <= 80 else { return nil }
        // Require at least one letter so a residual "-" / ":" isn't taken as a description.
        let letters = cleaned.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
        return letters >= 2 ? cleaned : nil
    }

    // MARK: - OCR text sandboxing (SEC-209)

    /// SEC-209: strip control characters and Unicode bidi *override/embedding/isolate* controls from
    /// OCR-derived free text before it becomes a candidate's merchant and is stored / later displayed.
    /// A malicious statement or receipt can embed these so the rendered row spoofs a value the user never
    /// confirmed (e.g. an RLO override making "gnp.exe" display as "exe.png", or a NUL corrupting logs).
    ///
    /// Removed:
    ///   • C0/C1 control characters (U+0000–U+001F, U+007F–U+009F) except `\t` (kept, benign once stored);
    ///   • directional marks U+200E/U+200F/U+061C (LRM/RLM/ALM);
    ///   • bidi overrides/embeddings U+202A–U+202E (LRE/RLE/PDF/LRO/RLO);
    ///   • bidi isolates U+2066–U+2069 (LRI/RLI/FSI/PDI).
    ///
    /// This does not harm Arabic/RTL: legitimate Arabic is laid out RTL by the Unicode Bidi Algorithm from
    /// the letters themselves — these override controls only appear when the natural direction is forced.
    /// Ordinary Arabic letters, marks, and punctuation pass through unchanged.
    static func sanitizeOCRText(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(s.unicodeScalars.count)
        for scalar in s.unicodeScalars {
            switch scalar.value {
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

    /// SEC-209: sandbox a raw OCR-derived merchant string for storage — strip control/bidi controls, trim
    /// (a dropped control can leave stray whitespace), length-bound, and collapse an empty result to `nil`
    /// so a field that was *only* control characters isn't stored as an empty merchant.
    static func sanitizedMerchant(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = sanitizeOCRText(raw)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.count <= 80 else { return nil }
        return cleaned
    }
}

enum StatementTableError: Error { case unverified }

extension StatementTextParser {
    private enum Column: Int, CaseIterable {
        case postedDate, valueDate, description, debit, credit, balance

        init?(heading: String) {
            switch heading.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "date", "post date", "transaction date": self = .postedDate
            case "value date": self = .valueDate
            case "description", "narration", "details": self = .description
            case "debit": self = .debit
            case "credit": self = .credit
            case "balance", "running balance": self = .balance
            default: return nil
            }
        }
    }

    private struct BankColumns {
        let centers: [Column: CGFloat]

        init?(_ header: [OCRLine]) {
            var centers: [Column: CGFloat] = [:]
            for item in header {
                guard let column = Column(heading: item.text) else { continue }
                guard centers.updateValue(item.boundingBox.midX, forKey: column) == nil else { return nil }
            }
            let required: [Column] = [.postedDate, .description, .debit, .credit, .balance]
            guard required.allSatisfy({ centers[$0] != nil }) else { return nil }
            let ordered = Column.allCases.compactMap { centers[$0] }
            guard zip(ordered, ordered.dropFirst()).allSatisfy({ $0 < $1 }) else { return nil }
            self.centers = centers
        }

        func cells(in row: [OCRLine]) -> [Column: String] {
            var cells: [Column: String] = [:]
            let columns = Column.allCases.filter { centers[$0] != nil }
            for item in row {
                // Header centers distinguish the compact date and amount observations.
                let x = item.boundingBox.midX
                guard let column = columns.min(by: {
                    abs(centers[$0, default: 0] - x) < abs(centers[$1, default: 0] - x)
                }) else { continue }
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                cells[column] = cells[column].map { $0 + " " + text } ?? text
            }
            return cells
        }
    }

    /// Use page-local column geometry and a single balance chain across all pages. Attachments that
    /// cannot prove the movement columns never fall back to a guessed debit or receipt date.
    static func parseOMRBankTable(pages: [[OCRLine]], deadline: ContinuousClock.Instant? = nil) throws -> [StatementCandidate] {
        func checkBudget() throws {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline { throw OnDeviceOCRError.limitExceeded }
        }
        try checkBudget()
        guard pages.first?.contains(where: {
            TemplateRegex.contains($0.text, pattern: #"^(?:currency\s*[: ]\s*)?OMR$|\b(?:account currency|currency)\s*[: ]\s*OMR\b"#)
        }) == true else { throw StatementTableError.unverified }

        var result: [StatementCandidate] = []
        var previous: Money?
        var previousDate: Date?
        var opening: Money?
        var closing: Money?
        for page in pages {
            try checkBudget()
            let rows = visualRows(from: page)
            guard let index = rows.firstIndex(where: { BankColumns($0) != nil }),
                  let columns = BankColumns(rows[index]) else { throw StatementTableError.unverified }
            let summaryRows = Array(rows[..<index])
            if let printedOpening = try balanceLabel("opening balance", in: summaryRows) {
                if let opening, opening != printedOpening { throw StatementTableError.unverified }
                opening = printedOpening
                if previous == nil { previous = printedOpening }
            }
            if let printedClosing = try balanceLabel("closing balance", in: summaryRows) {
                if let closing, closing != printedClosing { throw StatementTableError.unverified }
                closing = printedClosing
            }

            var pageCount = 0
            for row in rows.dropFirst(index + 1) {
                try checkBudget()
                let cells = columns.cells(in: row)
                let postText = cells[.postedDate] ?? ""
                guard let date = strictStatementDate(postText) else {
                    if [Column.debit, .credit, .balance].contains(where: {
                        statementMoney(cells[$0]) != nil
                    }) {
                        throw StatementTableError.unverified
                    }
                    continue
                }
                let valueDate = strictStatementDate(cells[.valueDate] ?? "")
                if columns.centers[.valueDate] != nil && valueDate == nil { throw StatementTableError.unverified }
                guard previousDate.map({ $0 <= date }) ?? true else { throw StatementTableError.unverified }
                let debit = try movementCell(cells[.debit])
                let credit = try movementCell(cells[.credit])
                guard (debit == nil) != (credit == nil),
                      let amount = debit ?? credit,
                      let balance = statementMoney(cells[.balance]) else { throw StatementTableError.unverified }
                let direction: TransactionDirection = debit == nil ? .credit : .debit
                let canImport = previous != nil
                if let previous {
                    let expected = direction == .credit ? try previous.adding(amount) : try previous.subtracting(amount)
                    guard expected == balance else { throw StatementTableError.unverified }
                }
                previous = balance
                previousDate = date
                pageCount += 1
                result.append(StatementCandidate(
                    amount: amount, direction: direction, date: date,
                    merchant: sanitizedMerchant(cells[.description]), rawLine: row.map(\.text).joined(separator: "  "),
                    valueDate: valueDate, canImport: canImport
                ))
            }
            guard pageCount > 0 else { throw StatementTableError.unverified }
        }
        guard result.count > 1 || (!result.isEmpty && opening != nil),
              closing.map({ $0 == previous }) ?? true else { throw StatementTableError.unverified }
        return result
    }

    private static func strictStatementDate(_ text: String) -> Date? {
        guard TemplateRegex.contains(text, pattern: #"^\d{2}/\d{2}/\d{4}$"#) else { return nil }
        return TemplateRegex.parseDate(TemplateRegex.normalize(text), formats: ["dd/MM/yyyy"], alreadyNormalized: true)
    }

    private static func movementCell(_ text: String?) throws -> Money? {
        guard let text, !["", "-", "—", "–"].contains(text) else { return nil }
        guard let amount = statementMoney(text), !amount.isNegative else { throw StatementTableError.unverified }
        return amount.isZero ? nil : amount
    }

    private static func statementMoney(_ text: String?) -> Money? {
        guard let text, let amount = TemplateRegex.firstGroup(
            in: text, pattern: #"^\s*(?:OMR|RO\.?|ر\.?ع\.?|﷼|B)?\s*([+-]?(?:\d+|\d{1,3}(?:,\d{3})+)\.\d{3})\s*$"#
        ) else { return nil }
        return try? Money(decimalString: amount.replacingOccurrences(of: ",", with: ""), currency: .omr)
    }

    private static func balanceLabel(_ label: String, in rows: [[OCRLine]]) throws -> Money? {
        for (index, row) in rows.enumerated() {
            guard let heading = row.first(where: { $0.text.lowercased().contains(label) }) else { continue }
            let nearby = row + (rows.indices.contains(index + 1) ? rows[index + 1] : [])
            let amounts = nearby.filter { $0.boundingBox.minX > heading.boundingBox.minX - 0.025 }
                .sorted { abs($0.boundingBox.minX - heading.boundingBox.minX) < abs($1.boundingBox.minX - heading.boundingBox.minX) }
            if let value = amounts.lazy.compactMap({ statementMoney($0.text) }).first { return value }
            throw StatementTableError.unverified
        }
        return nil
    }
}


enum StatementLedgerMatch: Equatable, Sendable {
    case possible(Set<UUID>), recorded
    static let none = Self.possible([])
    var possibleMatches: Set<UUID> {
        if case .possible(let ids) = self { return ids }
        return []
    }

    static func evaluate(_ row: StatementCandidate, rowReference: String, accountId: UUID,
                         inboxId: UUID, transactions: [Transaction]) -> Self {
        let sourceReference = bankReference(in: row.rawLine)
        var possible: Set<UUID> = []
        for transaction in transactions
        where transaction.accountId == accountId || transaction.accountId == inboxId {
            if transaction.accountId == accountId, transaction.reference == rowReference { return .recorded }
            guard transaction.status.affectsBalance, transaction.direction == row.direction,
                  transaction.amount.currency == row.amount.currency else { continue }
            let nearbyDate = [row.date, row.valueDate].compactMap { $0 }.contains {
                abs(transaction.date.timeIntervalSince($0)) <= 6 * 86_400
            }
            guard nearbyDate else { continue }
            if let sourceReference, bankReference(in: transaction.rawMessage) == sourceReference {
                if transaction.amount == row.amount { return .recorded }
                possible.insert(transaction.id)
            } else if transaction.amount == row.amount || resemblesCardSettlement(row, transaction: transaction) {
                possible.insert(transaction.id)
            }
        }
        return .possible(possible)
    }

    /// A different card authorization amount is suggestive evidence only. Exact money values,
    /// statement dates and the original bank alert remain intact until the user decides.
    private static func resemblesCardSettlement(_ row: StatementCandidate, transaction: Transaction) -> Bool {
        let posted = row.amount.amountMinor
        let authorized = transaction.amount.amountMinor
        guard row.direction == .debit, posted > 0, authorized > 0,
              abs(posted - authorized) <= max(20, posted / 100),
              let raw = transaction.rawMessage,
              let alertMerchant = TemplateRegex.firstGroup(
                in: raw, pattern: #"^\s*Card of a/c\b[^\n]+\bused for\b[^\n]+?\bat\s+(.+?)\s+on\s+\d"#
              ),
              let statementMerchant = TemplateRegex.firstGroup(
                in: row.merchant ?? row.rawLine, pattern: #"\bPOS\s+\d{5,7}[- ]+([A-Za-z][A-Za-z0-9]+)"#
              )
        else { return false }
        let ordinaryWords = alertMerchant.lowercased().split { !$0.isLetter && !$0.isNumber }
        return statementMerchant.count >= 3 && ordinaryWords.contains(Substring(statementMerchant.lowercased()))
    }

    static func bankReference(in text: String?) -> String? {
        guard let text else { return nil }
        return TemplateRegex.firstGroup(
            in: text,
            pattern: #"\b(?:txn\s+id|transfer\s+ref|ref|mobile payment (?:from|for))\s*[.:]?\s*((?:BNZWMB|BMCT|MTHQ|IZZB|NBOMMB)[a-z0-9]{8,12})\b"#
        )
    }
}

struct StatementImportSelection: Sendable {
    let candidate: StatementCandidate
    let reference: String
    let reviewedMatches: Set<StatementMatchEvidence>
}

protocol VerifiedStatementImporting: TransactionRepository {
    func importStatement(_ selections: [StatementImportSelection], accountId: UUID, inboxId: UUID) async throws -> StatementImportResult
}
