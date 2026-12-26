// The single source of truth for STRICT, machine-readable AI request/response contracts.
//
// Every AI touchpoint (on-device guided generation, the cloud edge functions, and the AI-suggested-regex
// feature) speaks one of the templates defined here. The point is that a model NEVER replies in free-form
// prose: each task carries (a) a fixed system instruction, (b) a JSON Schema the response must satisfy,
// and (c) a tolerant decoder that turns the model's JSON into a typed value — returning `nil` (never
// throwing into the pipeline) when the model misbehaves, so a bad completion degrades to "no opinion"
// rather than a crash or a wrong transaction.
//
// HOW IT IS USED
//  • On-device (FoundationModels) uses @Generable structs whose field descriptions mirror `extract`'s
//    schema, plus `AIContract.extractSystemInstruction` as the session instructions — so the on-device
//    prompt and this contract can't drift apart.
//  • The AI-suggested-regex feature (and the opt-in training-data share) use `RegexSuggestion`.
//
// Keeping the schemas here (not inline at each call site) means one reviewed contract, one place to tighten
// wording, and decoders that are unit-tested without a network or a model.
import Foundation

/// The polarity/shape of a transaction a regex template is meant to capture — part of the key under which
/// an AI-suggested regex is requested and shared (bank + language + transaction type).
public enum AITransactionType: String, Codable, CaseIterable, Sendable {
    case debit, credit, transfer, balanceOnly
}

/// The language register of a bank message — the other half of the regex-suggestion key. `mixed` is common
/// in the Gulf (Arabic body, Latin merchant/▽amount).
public enum AIMessageLanguage: String, Codable, CaseIterable, Sendable {
    case arabic = "ar"
    case english = "en"
    case mixed
}

/// A reusable AI task contract: the system instruction the model is given and the JSON Schema its reply
/// must satisfy. The `jsonSchema` string is valid JSON Schema and is exactly what the server passes to
/// the model's structured-output config; it doubles as documentation.
public struct AITaskTemplate: Sendable {
    public let name: String
    public let system: String
    public let jsonSchema: String
}

public enum AIContract {

    // MARK: - Shared preamble

    /// Prepended to every system instruction: the non-negotiable "be a machine, not a chatbot" rules.
    public static let strictPreamble = """
    You are a deterministic field extractor for a personal-finance app. Reply with ONLY a single JSON \
    object that satisfies the provided schema — no prose, no markdown, no code fences, no explanation. \
    Use ONLY values that appear in the input; never invent, translate, or reformat a value. Leave a \
    field empty/absent when the input does not contain it. If you are unsure, prefer empty over a guess.
    """

    // MARK: - 1) Extraction (recover fields from a raw bank message)

    public static let extractSystemInstruction = """
    \(strictPreamble)
    Task: extract the fields of a SINGLE bank SMS or email transaction notification (Arabic, English, or \
    mixed). 'amount' is the transaction amount exactly as written (e.g. 12.500 or ٧.١٨٦). 'direction' is \
    "debit" when money LEFT the account, "credit" when money CAME IN. 'date' is the date/time exactly as \
    written. 'merchant' is the merchant or beneficiary name if present. An OTP, promo, login/security \
    alert, or balance-only message has no transaction — return empty fields.
    """

    public static let extract = AITaskTemplate(
        name: "extract",
        system: extractSystemInstruction,
        jsonSchema: """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["amount", "direction", "date", "merchant"],
          "properties": {
            "amount":    { "type": "string", "description": "Transaction amount exactly as written; empty if none." },
            "direction": { "type": "string", "enum": ["debit", "credit", ""], "description": "debit=money out, credit=money in; empty if unknown." },
            "date":      { "type": "string", "description": "Date/time exactly as written; empty if none." },
            "merchant":  { "type": "string", "description": "Merchant/beneficiary name; empty if none." }
          }
        }
        """
    )

    // AI-4 (schema_version 2, see docs/server-wire-contract.md): `ai-extract` also accepts a BATCH
    // request `{ items: [{ rawMessage, senderId? }, ...] }` and returns `{ items: [...] }`, index-aligned,
    // each item using this SAME `extract` schema per entry — `CloudAIClient.extractTransactionsChunk`
    // builds and decodes it (iOS App/.../Services/AIClient.swift); the server builds the actual batch
    // prompt from the structured items array (server/supabase/functions/ai-extract/index.ts
    // buildExtractUserPrompt), so there is no on-device batch prompt to define here. The single-message
    // shape above is unchanged and remains what on-device (FoundationModels) guided generation mirrors.

    // AI-1 (schema_version 3, see docs/server-wire-contract.md): a request MAY also carry `known` (fields
    // the deterministic parse already recovered) + `missing` (which of amount/direction/date/merchant
    // still need recovering). When present, the server constrains ITS reply schema to exactly `missing` —
    // the schema above is the back-compat case (`missing` == every field, i.e. nothing known). See
    // `AIKnownFields` below and docs/ai-prompts.md §2 for the narrowed-schema shape.

    // MARK: - 1b) AI-1 — known/missing (send what's already recovered; ask only for the gap)

    /// Fields a deterministic parse already recovered, sent alongside an extraction request so the server
    /// can constrain its reply to exactly the gap instead of re-deriving (and risking contradicting)
    /// everything from scratch. Every field is an OPTIONAL STRING — the same shape `ai-extract`'s reply
    /// fields use (the model only ever LOCATES text; `AIExtraction.fromModel` does all typed parsing) — so
    /// merging a known value back over a reply is a plain string substitution, never a type conversion.
    public struct AIKnownFields: Codable, Equatable, Sendable {
        public var amount: String?
        public var currency: String?
        public var direction: String?
        public var date: String?
        public var merchant: String?

        public init(amount: String? = nil, currency: String? = nil, direction: String? = nil,
                    date: String? = nil, merchant: String? = nil) {
            self.amount = amount; self.currency = currency; self.direction = direction
            self.date = date; self.merchant = merchant
        }

        /// Nothing known — the pre-AI-1 default. A caller with no partial parse to hand the server passes
        /// this (paired with `missing: ParsedFieldKind.aiExtractable`), which reproduces the exact
        /// pre-AI-1 request/schema (every field asked for).
        public static let none = AIKnownFields()

        public var isEmpty: Bool {
            amount == nil && currency == nil && direction == nil && date == nil && merchant == nil
        }
    }

    // MARK: - 2) Validation (value-free verdict on a regex extraction)

    public static let validate = AITaskTemplate(
        name: "validate",
        system: """
        \(strictPreamble)
        Task: judge a regex extraction WITHOUT proposing replacement values. For each of amount, direction, \
        date, say only whether the extracted value disagrees with the message or is confirmed by it. You may \
        not return new values — only the lists 'disagreements' and 'confirmations'. A field you are unsure \
        about belongs in NEITHER list.
        """,
        jsonSchema: """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["disagreements", "confirmations"],
          "properties": {
            "disagreements": { "type": "array", "items": { "type": "string", "enum": ["amount", "direction", "date"] } },
            "confirmations": { "type": "array", "items": { "type": "string", "enum": ["amount", "direction", "date"] } }
          }
        }
        """
    )

    // MARK: - 3) Categorization (pick one category id from a fixed list)

    /// Build the categorize schema bound to a concrete candidate-id set, so the model can only return an id
    /// that exists (or "none"). Mirrors the server `ai-categorize` function's schema.
    public static func categorizeSchema(categoryIds: [String]) -> String {
        let ids = (categoryIds + ["none"]).map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["categoryId", "confidence"],
          "properties": {
            "categoryId": { "type": "string", "enum": [\(ids)] },
            "confidence": { "type": "string", "enum": ["low", "medium", "high"] }
          }
        }
        """
    }

    public static let categorizeSystem = """
    \(strictPreamble)
    Task: choose exactly one category id for a transaction from the fixed candidate list. A debit is spending \
    (expense/transfer); a credit is money in (income/transfer); respect direction. If none clearly fit, return \
    "categoryId":"none". Never invent an id outside the list.
    """

    // MARK: - 4) Merchant normalization (canonical brand name)

    public static let normalizeMerchant = AITaskTemplate(
        name: "normalizeMerchant",
        system: """
        \(strictPreamble)
        Task: return the clean, canonical brand/merchant name for a noisy merchant string (e.g. \
        "LULU HYPERMARKET BARKA OM" -> "Lulu Hypermarket"). Keep it the real brand; do not add a city, branch \
        number, or country. If the string is not a recognizable merchant, return it lightly cleaned.
        """,
        jsonSchema: """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["canonical", "confidence"],
          "properties": {
            "canonical":  { "type": "string" },
            "confidence": { "type": "string", "enum": ["low", "medium", "high"] }
          }
        }
        """
    )

    // MARK: - 5) Regex suggestion (the AI-recommended template per bank + language + txn type)

    public static let suggestRegex = AITaskTemplate(
        name: "suggestRegex",
        system: """
        \(strictPreamble)
        Task: given ONE confirmed bank-message example and the correct fields, produce a robust, ANCHORED \
        regular expression set that re-extracts the same shape from future messages of this format. Anchor \
        each numeric capture on the literal label word before it (e.g. the word before the amount), so the \
        amount and balance never capture the same number. Use capture group 1 for each value. 'amountPattern' \
        is required; the others are optional. Provide 'dateFormats' as DateFormatter patterns matching \
        'datePattern'. Set 'defaultDirection' only when the message carries no debit/credit keyword. Patterns \
        must be valid ICU/NSRegularExpression syntax.
        """,
        jsonSchema: """
        {
          "type": "object",
          "additionalProperties": false,
          "required": ["amountPattern", "language", "transactionType"],
          "properties": {
            "amountPattern":    { "type": "string" },
            "balancePattern":   { "type": "string" },
            "datePattern":      { "type": "string" },
            "dateFormats":      { "type": "array", "items": { "type": "string" } },
            "debitKeyword":     { "type": "string" },
            "creditKeyword":    { "type": "string" },
            "defaultDirection": { "type": "string", "enum": ["debit", "credit"] },
            "language":         { "type": "string", "enum": ["ar", "en", "mixed"] },
            "transactionType":  { "type": "string", "enum": ["debit", "credit", "transfer", "balanceOnly"] }
          }
        }
        """
    )

    // MARK: - User-prompt builders (the variable half of each request)

    public static func extractUserPrompt(rawMessage: String, senderId: String?) -> String {
        var prompt = "Bank message:\n\(rawMessage)"
        if let senderId, !senderId.isEmpty { prompt += "\nSender: \(senderId)" }
        return prompt
    }

    public static func suggestRegexUserPrompt(
        rawMessage: String,
        amountText: String,
        direction: AITransactionType,
        balanceText: String?,
        language: AIMessageLanguage,
        bankId: String?
    ) -> String {
        var lines = [
            "Example message:\n\(rawMessage)",
            "Correct amount: \(amountText)",
            "Direction: \(direction.rawValue)",
            "Language: \(language.rawValue)",
        ]
        if let balanceText, !balanceText.isEmpty { lines.append("Correct balance: \(balanceText)") }
        if let bankId, !bankId.isEmpty { lines.append("Bank: \(bankId)") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Strict decoders (tolerant: nil on any deviation, never throw)

    /// The strings-only extraction reply. Converted to a typed `AIExtraction` by `AIExtraction.fromModel`,
    /// reusing the app's deterministic money/date/direction parsing — so the model only LOCATES fields.
    /// AI-1: every field is OPTIONAL — the server only includes a field in the reply when it was asked
    /// for (see `missing` on the request); a field the caller already told the server it `known`s is
    /// never echoed back. `decodeExtraction` below treats an absent field as empty, matching the
    /// pre-AI-1 "ask everything, get everything" shape when no `known`/`missing` was ever sent.
    public struct ExtractionReply: Codable, Equatable, Sendable {
        public let amount: String?
        public let direction: String?
        public let date: String?
        public let merchant: String?
    }

    public struct ValidationReply: Codable, Equatable, Sendable {
        public let disagreements: [String]
        public let confirmations: [String]
    }

    public struct CategoryReply: Codable, Equatable, Sendable {
        public let categoryId: String
        public let confidence: String
    }

    public struct MerchantReply: Codable, Equatable, Sendable {
        public let canonical: String
        public let confidence: String
    }

    /// Decode any contract reply from the model's raw text, stripping an accidental ```json fence first.
    /// Returns `nil` on malformed JSON or schema mismatch — the caller then keeps the deterministic result.
    public static func decode<T: Decodable>(_ type: T.Type, from text: String) -> T? {
        let cleaned = stripCodeFence(text)
        guard let data = cleaned.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public static func decodeExtraction(_ text: String) -> AIExtraction? {
        guard let reply = decode(ExtractionReply.self, from: text) else { return nil }
        // No known/missing context here — an absent field degrades to "", exactly as a malformed/blank
        // model field always has (pre-AI-1 behaviour, for a caller with nothing already known).
        return AIExtraction.fromModel(amount: reply.amount ?? "", direction: reply.direction ?? "",
                                      date: reply.date ?? "", merchant: reply.merchant ?? "")
    }

    public static func decodeRegexSuggestion(_ text: String) -> RegexSuggestion? {
        decode(RegexSuggestion.self, from: text)
    }

    /// Remove a leading/trailing markdown code fence if the model added one despite instructions.
    static func stripCodeFence(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            // drop the opening fence line (``` or ```json) and the closing fence
            if let firstNewline = s.firstIndex(of: "\n") { s = String(s[s.index(after: firstNewline)...]) }
            if let fence = s.range(of: "```", options: .backwards) { s = String(s[..<fence.lowerBound]) }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - AI-1: which `ParsedFieldKind`s an `ai-extract` request/reply can speak to

public extension ParsedFieldKind {
    /// The subset of `ParsedFieldKind` the `ai-extract` contract can recover/receive as known|missing.
    /// `accountRef`/`balance`/`institution` are resolved elsewhere (deterministically, or not at all by
    /// AI) and are never sent to or requested from this endpoint — a caller-supplied `missing` outside
    /// this set is narrowed to it before it ever reaches the wire (see `CloudAIClient.extractTransaction`).
    static let aiExtractable: Set<ParsedFieldKind> = [.amount, .direction, .date, .merchant]
}

public extension ParseResult {
    /// This parse's already-recovered fields, in the string shape `AIContract.AIKnownFields` (and so the
    /// `ai-extract` wire request) expects — `nil` per field when this parse didn't extract it. Mirrors
    /// `AIExtraction.fromModel`'s conversion in reverse: `amount`'s decimal text + its currency code
    /// separately, so the server (and a merge back through `fromModel`) can reconstruct the same `Money`.
    var aiKnownFields: AIContract.AIKnownFields {
        AIContract.AIKnownFields(
            amount: amount.value?.decimalString,
            currency: amount.value?.currency.code,
            direction: direction.value?.rawValue,
            date: date.value.map { AIKnownFieldsDate.string($0) },
            merchant: merchant.value
        )
    }

    /// Which of the four `ai-extract`-recoverable fields (`ParsedFieldKind.aiExtractable`) this parse
    /// still lacks — the `missing` set to hand an AI extraction fallback call so the server (or an
    /// on-device model) is constrained to exactly the gap instead of re-deriving everything.
    var aiMissingFields: Set<ParsedFieldKind> {
        var out: Set<ParsedFieldKind> = []
        if amount.value == nil    { out.insert(.amount) }
        if direction.value == nil { out.insert(.direction) }
        if date.value == nil      { out.insert(.date) }
        if merchant.value == nil  { out.insert(.merchant) }
        return out
    }
}

/// The AI known-fields wire format has never included fractional seconds. Configure once and only read
/// the formatter afterward; using SyncDate here would change the request payload shape.
private enum AIKnownFieldsDate {
    private static let lock = NSLock()
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func string(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }
}

// MARK: - RegexSuggestion (AI-recommended regex; also the training-share payload)

/// An AI-recommended regex template for a bank + language + transaction-type combination — the payload the
/// "AI recommended regex systems" feature produces and the opt-in training-data share uploads. It is a
/// **superset** of the fields a `CustomTemplate` needs, plus the metadata (`language`, `transactionType`,
/// `bankId`) that keys the shared corpus. Decodable straight from `AIContract.suggestRegex`'s schema.
public struct RegexSuggestion: Codable, Equatable, Sendable {
    public var amountPattern: String
    public var balancePattern: String?
    public var datePattern: String?
    public var dateFormats: [String]?
    public var debitKeyword: String?
    public var creditKeyword: String?
    public var defaultDirection: TransactionDirection?
    public var language: AIMessageLanguage
    public var transactionType: AITransactionType
    public var bankId: String?

    public init(amountPattern: String, balancePattern: String? = nil, datePattern: String? = nil,
                dateFormats: [String]? = nil, debitKeyword: String? = nil, creditKeyword: String? = nil,
                defaultDirection: TransactionDirection? = nil,
                language: AIMessageLanguage, transactionType: AITransactionType, bankId: String? = nil) {
        self.amountPattern = amountPattern; self.balancePattern = balancePattern
        self.datePattern = datePattern; self.dateFormats = dateFormats
        self.debitKeyword = debitKeyword; self.creditKeyword = creditKeyword
        self.defaultDirection = defaultDirection
        self.language = language; self.transactionType = transactionType; self.bankId = bankId
    }

    /// Whether every supplied pattern compiles as a regex — gate before turning an AI/shared suggestion into
    /// a live template, so a malformed pattern can never crash extraction.
    ///
    /// Validity is memoized per exact pattern set (`PatternValidityCache`) so repeated checks — and the
    /// second check inside `toCustomTemplate` — don't re-run the ICU compiler on the same patterns. Semantics
    /// are unchanged: every supplied pattern must compile, and an empty set is valid.
    public var patternsAreValid: Bool {
        RegexSuggestion.validityCache.isValid([amountPattern, balancePattern, datePattern].compactMap { $0 })
    }

    /// Process-wide memo of `pattern-set -> validity`, compiling each pattern's `NSRegularExpression` once.
    private static let validityCache = PatternValidityCache()

    /// Thread-safe cache keyed on the exact (ordered) pattern set. A miss compiles each pattern once via the
    /// ICU engine and stores the result; a hit skips compilation entirely.
    private final class PatternValidityCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cache: [[String]: Bool] = [:]

        func isValid(_ patterns: [String]) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if let cached = cache[patterns] { return cached }
            let valid = patterns.allSatisfy { (try? NSRegularExpression(pattern: $0)) != nil }
            cache[patterns] = valid
            return valid
        }
    }

    /// Bridge to an on-device `CustomTemplate`, or `nil` if any pattern is invalid. The AI only *located*
    /// the patterns; extraction still runs the app's deterministic code, so a suggestion can never produce
    /// a malformed value — only match (or fail to match) a shape.
    public func toCustomTemplate(name: String, senderId: String? = nil) -> CustomTemplate? {
        guard patternsAreValid else { return nil }
        return CustomTemplate(
            name: name,
            senderId: senderId,
            amountPattern: amountPattern,
            balancePattern: balancePattern,
            datePattern: datePattern,
            dateFormats: dateFormats,
            debitKeyword: debitKeyword,
            creditKeyword: creditKeyword,
            defaultDirection: defaultDirection
        )
    }
}
