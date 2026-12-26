// Deterministic receipt parser — turns OCR'd receipt lines into a low-confidence `ParseResult` for review.
//
// PRODUCT RULES honoured here:
//   - Deterministic + offline: no AI, no network. Pure heuristics over the recognized lines.
//   - Money is integer minor units + currency; OMR is 3-decimal. All amount parsing goes through
//     `Money.parse` (via `TemplateRegex`), never a hand-rolled 2-decimal assumption.
//   - OCR is fuzzy, so results default to **low** confidence → the ingestion path routes them to the
//     review queue where the user confirms/edits, per the accept-with-confidence policy.
//
// A receipt isn't a bank SMS, so the bank templates don't fit; instead this reads the *shape* of a
// receipt: a prominent top line (merchant), a total (keyword-preferred, else the largest amount), a
// currency, and a date. Amount + currency are the minimum for a usable transaction; a missing date falls
// back to "now" at the ingestion layer (already low confidence → review).
import Foundation

/// The outcome of parsing an OCR'd receipt: a `ParseResult` plus the raw merchant guess (so the caller can
/// stamp `merchantName` before persisting). `nil` when no amount could be found at all.
public struct ReceiptParseOutcome: Sendable {
    public let result: ParseResult
    /// The merchant heuristic's best guess (prominent top line), or nil when none was confident.
    public let merchantGuess: String?

    public init(result: ParseResult, merchantGuess: String?) {
        self.result = result
        self.merchantGuess = merchantGuess
    }
}

/// Deterministic receipt field extraction from ordered OCR lines. Stateless namespace; pure + testable.
public enum ReceiptTextParser {

    /// Keywords (EN + Arabic MSA) whose presence on a line marks its amount as the receipt total, so a
    /// "TOTAL 12.500" line wins over an earlier "Item 3.000". Matched case-insensitively against the
    /// Arabic-folded line (harakāt/variants tolerated) so "الإجمالي"/"المجموع"/"الاجمالي" all hit.
    static let totalKeywords = [
        "grand total", "total due", "amount due", "total", "amount", "balance due",
        "الإجمالي", "الاجمالي", "المجموع", "الاجمالى", "الإجمالى", "المبلغ", "الاجمالي المستحق"
    ]

    /// The keyword list put through the SAME normalizer as the text it is matched against.
    ///
    /// Callers fold the line (أ/إ/آ → ا, harakāt and tatweel dropped) before matching, so a keyword
    /// written WITH a hamza — "الإجمالي" — can never match on its own; it only works today because the
    /// folded spelling "الاجمالي" happens to be listed beside it. Folding both sides makes that redundancy
    /// unnecessary and stops the next keyword anyone adds from silently never matching.
    /// (`StatementTextParser` had the same bug for real: "إيداع" was listed without its folded twin, so
    /// salary credits were booked as debits.)
    static let totalKeywordsFolded = totalKeywords.map { TemplateRegex.foldArabicForMatch($0).lowercased() }

    /// A currency amount anywhere on a line: an optional currency marker plus the shared amount body.
    /// Reuses `TemplateRegex.amountBody` so the fraction rules (0–3 decimals, OMR-safe) match the rest of
    /// the parser stack. Group 1 is the numeric body.
    static let amountPattern = #"(?:OMR|RO\.?|R\.?O\.?|ر\.?ع\.?|USD|AED|SAR|QAR|BHD|KWD|EUR|GBP|\$|£|€)?\s*"# + TemplateRegex.amountBody

    /// Parse recognized receipt lines into a low-confidence `ParseResult`. Returns `nil` only when no
    /// currency amount could be extracted at all (nothing storable). `source` lets the caller stamp the
    /// intake origin; the receipt image id is attached to the transaction separately by the caller.
    public static func parse(lines: [OCRLine], source: ImportSource, now: Date = Date()) -> ReceiptParseOutcome? {
        let texts = lines.map(\.text)
        let joined = texts.joined(separator: "\n")

        // Currency: detect once over the whole receipt (shares the parser stack's detector, OMR default).
        let currency = TemplateRegex.detectCurrency(in: joined)

        // Total: prefer a keyword-tagged line's amount; else the largest currency amount on the receipt.
        guard let total = totalAmount(in: texts, currency: currency) else { return nil }

        // Merchant: the most prominent top line (see `merchant(from:)`).
        let merchantGuess = merchant(from: lines)

        // Date: first parseable date anywhere on the receipt (many receipt date formats tried).
        let date = firstDate(in: joined)

        // A receipt purchase is a debit (money out). This is a heuristic, hence low confidence + review.
        let amountField = ParsedField(value: total, confidence: Confidence.low)
        let directionField = ParsedField<TransactionDirection>(value: .debit, confidence: .low)
        let dateField = ParsedField<Date>(value: date, confidence: .low)
        let merchantField = ParsedField<String>(
            value: merchantGuess,
            confidence: merchantGuess == nil ? .low : Confidence(level: .low, score: 0.3)
        )

        let result = ParseResult(
            rawMessage: joined,
            senderId: nil,
            bankId: nil,
            importSource: source,
            amount: amountField,
            direction: directionField,
            date: dateField,
            merchant: merchantField,
            provenance: .heuristic
        )
        return ReceiptParseOutcome(result: result, merchantGuess: merchantGuess)
    }

    // MARK: - Total amount

    /// The receipt total. First look for a line carrying a total/amount keyword and pull the largest
    /// amount *on that line*; if no keyword line yields an amount, fall back to the single largest
    /// currency amount anywhere on the receipt (receipts print the total in the biggest figure).
    static func totalAmount(in lines: [String], currency: Currency) -> Money? {
        // 1) Keyword-tagged lines (bottom-up: totals sit near the end of a receipt).
        for line in lines.reversed() {
            let folded = TemplateRegex.foldArabicForMatch(line).lowercased()
            guard totalKeywordsFolded.contains(where: { folded.contains($0) }) else { continue }
            if let money = largestAmount(in: line, currency: currency) { return money }
        }
        // 2) No keyword hit → the largest amount on the whole receipt.
        return largestAmount(in: lines.joined(separator: "\n"), currency: currency)
    }

    /// The largest valid `Money` among every currency amount in `text`, parsed via the shared money
    /// helper (so OMR's 3-decimal scale and the Arabic-Indic digit folding both apply). `nil` when none.
    ///
    /// MA-04: a bare whole number with neither an explicit currency marker nor a decimal fraction (a
    /// phone number, a reference figure) is not trusted as a candidate total — it must carry one or the
    /// other. A bare integer without a fraction is additionally bounded to ≤6 digits even when it does
    /// carry a currency marker, so a misread reference/phone number next to a stray currency word can't
    /// become "the total" (a real receipt total realistically fits in 6 digits).
    static func largestAmount(in text: String, currency: Currency) -> Money? {
        let raws = TemplateRegex.allMatches(in: text, pattern: amountPattern)
        var best: Money?
        for raw in raws {
            // Pull just the numeric body (strip any leading currency marker + spaces the pattern allowed).
            guard let bodyRaw = TemplateRegex.firstGroup(in: raw, pattern: amountPattern) else { continue }
            let cleaned = bodyRaw.replacingOccurrences(of: ",", with: "")
            let hasFraction = cleaned.contains(".")
            guard StatementTextParser.hasCurrencyMarkerOrFraction(raw) else { continue }
            let digitCount = cleaned.filter(\.isNumber).count
            guard hasFraction || digitCount <= 6 else { continue }
            guard let money = try? Money(decimalString: cleaned, currency: currency) else { continue }
            if best == nil || money.amountMinor > best!.amountMinor { best = money }
        }
        return best
    }

    // MARK: - Merchant

    /// The merchant guess: the most prominent line near the top of the receipt. "Prominent" = a top-region
    /// line (upper third) that reads like a name, not an amount/date/keyword line. Falls back to the first
    /// such line anywhere if nothing qualifies in the top region.
    static func merchant(from lines: [OCRLine]) -> String? {
        let candidatesTop = lines.filter { $0.boundingBox.midY >= 0.66 }   // upper third (Vision Y bottom-up)
        if let top = firstNameLike(candidatesTop) { return top }
        return firstNameLike(lines)
    }

    /// First line that looks like a merchant name: has letters, isn't dominated by digits, isn't a bare
    /// amount/date, and isn't a total/keyword line. Trimmed and length-bounded for display sanity.
    static func firstNameLike(_ lines: [OCRLine]) -> String? {
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2, text.count <= 60 else { continue }
            let letters = text.unicodeScalars.filter { CharacterSet.letters.contains($0) }.count
            let digits = text.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
            guard letters >= 2, letters >= digits else { continue }
            let folded = TemplateRegex.foldArabicForMatch(text).lowercased()
            if totalKeywordsFolded.contains(where: { folded.contains($0) }) { continue }
            // Skip lines that are essentially just a date/amount with a stray letter.
            if firstDate(in: text) != nil, letters < 4 { continue }
            return text
        }
        return nil
    }

    // MARK: - Date

    /// Receipt date formats real receipts print, tried in order via the shared date parser (strict,
    /// Asia/Muscat, fixed reference for omitted components). Covers numeric d/m/y, y-m-d, and month-name
    /// forms with or without a time.
    static let dateFormats = [
        "dd/MM/yyyy HH:mm", "dd/MM/yyyy", "dd-MM-yyyy HH:mm", "dd-MM-yyyy",
        "MM/dd/yyyy HH:mm", "MM/dd/yyyy",
        "yyyy-MM-dd HH:mm", "yyyy-MM-dd", "yyyy/MM/dd",
        "dd.MM.yyyy HH:mm", "dd.MM.yyyy",
        "dd MMM yyyy HH:mm", "dd MMM yyyy", "dd MMMM yyyy",
        "d MMM yyyy", "MMM dd, yyyy", "MMMM dd, yyyy"
    ]

    /// A token that looks like a date on a receipt, captured for parsing against `dateFormats`.
    static let datePattern =
        #"(\d{1,2}[\/\-\.]\d{1,2}[\/\-\.]\d{2,4}(?:\s+\d{1,2}:\d{2})?|\d{4}[\/\-]\d{1,2}[\/\-]\d{1,2}(?:\s+\d{1,2}:\d{2})?|\d{1,2}\s+[A-Za-z]{3,9}\.?\s+\d{2,4}(?:\s+\d{1,2}:\d{2})?|[A-Za-z]{3,9}\.?\s+\d{1,2},?\s+\d{2,4})"#

    /// First parseable date anywhere in `text`, or nil. Uses the shared strict multi-format date parser so
    /// an out-of-range token (13th month) is rejected rather than rolled into a wrong date.
    static func firstDate(in text: String) -> Date? {
        TemplateRegex.date(in: text, patterns: [datePattern], formats: dateFormats)
    }
}
