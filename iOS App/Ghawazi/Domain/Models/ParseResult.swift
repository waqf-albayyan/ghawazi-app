// The structured output of the parsing pipeline: extracted fields plus per-field confidence.
import Foundation

/// A single parsed field pairing an optional extracted value with its confidence.
///
/// `value` is nil when the regex found no match for this field — the confidence
/// score then reflects certainty of *absence*, not presence.
public struct ParsedField<T: Codable & Hashable & Sendable>: Hashable, Codable, Sendable {
    public let value: T?
    public let confidence: Confidence

    public init(value: T?, confidence: Confidence) {
        self.value = value
        self.confidence = confidence
    }

    public var isExtracted: Bool { value != nil }
}

/// NF-028 — parse-path provenance: a deterministic stamp recording **how** a transaction was
/// recognized, independent of (and never derived from) the spoofable sender string itself.
///
/// `bankId` records *which* bank a parse was attributed to, but not the *trust path* that produced
/// it: a precise sender-routed template and a last-ditch heuristic guess can both end up with the
/// same `bankId`. This tag lets review surfaces and per-bank telemetry distinguish a confident
/// sender-routed parse from a low-trust heuristic one. It is a diagnostic label only — it carries
/// **no** behaviour and never feeds confidence math (which stays field-derived). Ordered weakest →
/// strongest so `<` / `max` express trust comparisons directly.
public enum ParseProvenance: String, Codable, Hashable, Sendable, CaseIterable, Comparable {
    /// Provenance not stamped (e.g. manual entry, CSV import, or a construction site that predates
    /// the stamp). The default — keeps every existing `ParseResult(...)` call compiling unchanged.
    case unknown          = "unknown"
    /// AI extraction fabricated/recovered the fields (premium fallback). Lowest deterministic trust.
    case aiFallback       = "aiFallback"
    /// Format-agnostic positional heuristic — no template matched; fields inferred by position/anchors.
    case heuristic        = "heuristic"
    /// Generic / bank-agnostic structured template (anchored, medium-capped); a known sender's precise
    /// template missed (drift) and this recovered it, or no sender template exists.
    case genericTemplate  = "genericTemplate"
    /// A user-authored custom template matched (shared extractor path, not a built-in sender route).
    case customTemplate   = "customTemplate"
    /// A built-in bank template matched but the message arrived **without** a sender to route it
    /// (content-routed precise match) — precise fields, weaker attribution than a sender route.
    case templateNoSender = "templateNoSender"
    /// A built-in bank template matched **and** the sender resolved to that bank — the exact,
    /// highest-trust deterministic path.
    case exactSender      = "exactSender"

    /// Trust rank (higher = more trustworthy). Drives `Comparable` and review prioritisation.
    public var trustRank: Int {
        switch self {
        case .unknown:          return 0
        case .aiFallback:       return 1
        case .heuristic:        return 2
        case .genericTemplate:  return 3
        case .customTemplate:   return 4
        case .templateNoSender: return 5
        case .exactSender:      return 6
        }
    }

    public static func < (lhs: ParseProvenance, rhs: ParseProvenance) -> Bool {
        lhs.trustRank < rhs.trustRank
    }

    /// True for the deterministic paths a precise template produced (sender-routed or content-routed).
    /// Review can fast-path these and scrutinise the rest.
    public var isPreciseTemplate: Bool {
        self == .exactSender || self == .templateNoSender
    }

    /// True for the low-trust fuzzy paths that fabricated fields without a matching template.
    /// These warrant a closer review pass and a distinct telemetry bucket.
    public var isLowTrust: Bool {
        self == .heuristic || self == .aiFallback
    }

    /// Stable, PII-free bucket key for per-provenance telemetry tallies (counts-only, opt-in).
    /// Just the raw value — included so call sites don't reach for `.rawValue` ad hoc.
    public var telemetryKey: String { rawValue }
}

/// A bank/financial-institution identity: one case per deterministic template the parser ships, plus
/// `.other` (the user's own "my bank isn't listed" choice — `BankCatalog`'s catch-all onboarding option)
/// and `.unknown` (the parser could not tell which bank sent a message, or an account has no bank set).
///
/// Raw values are the exact same stable kebab-case ids the shipped `BankTemplate` conformers already
/// stamp onto `ParseResult.bankId` (verified against each template's `bankId` constant — this is where
/// `dhofar` → `"bank-dhofar"` and `omanNet` → `"omannet-bill"` come from; `BankCatalog.omanBanks` in
/// `OnboardingModels.swift` uses `"dhofar"` for its own picker id, a pre-existing, unrelated drift between
/// the onboarding catalog and the parser's real ids that this type does not attempt to fix). Because the
/// raw values mirror the parser's actual ids, this type is purely additive: `Institution(rawValue:)` on
/// any bank-id string that was already being persisted/parsed round-trips to the matching case with zero
/// data migration, and encoding an `Institution` (via the default `RawRepresentable` `Codable` synthesis)
/// writes back the identical String. `.unknown`'s raw value, `"unknown"`, is not and must never be any
/// `BankTemplate`'s `bankId` — see `isKnownBankTemplate` below.
///
/// This does **not** change `ParseResult.bankId`'s type (it stays `String?`) — that field, and every
/// existing call site across the parsing engine, is untouched. `Institution.resolve(bankId:)` is the
/// seam a caller should use to turn that raw optional string into an honest, always-displayable value
/// instead of a nil/blank field.
public enum Institution: String, Codable, Hashable, Sendable, CaseIterable {
    case bankMuscat         = "bank-muscat"
    case alizz              = "alizz"
    case meethaq            = "meethaq"
    case bankNizwa          = "bank-nizwa"
    case dhofar             = "bank-dhofar"
    case soharInternational = "sohar-international"
    case thawani            = "thawani"
    case omanNet            = "omannet-bill"
    /// The user explicitly picked "Other / not listed" in the onboarding bank picker (`BankCatalog`).
    /// A deliberate manual choice — distinct from `.unknown`, which nobody chose.
    case other              = "other"
    /// The parser could not resolve which bank sent a message (no sender match, no content anchor), or
    /// an account/transaction otherwise has no institution assigned. The honest label for "not
    /// identified" — used instead of leaving the field `nil`/blank so review, grouping, and display
    /// surfaces always have something concrete to show.
    case unknown            = "unknown"

    /// Localized display name (MSA Arabic), following the same convention as
    /// `Category.localizedName(locale:)` and `BankOption.name(locale:)` — bilingual domain data returns
    /// its own name rather than routing through the `Localizable.strings` UI-copy catalog.
    public func localizedName(locale: Locale = .current) -> String {
        let isArabic = locale.language.languageCode?.identifier == "ar"
        switch self {
        case .bankMuscat:         return isArabic ? "بنك مسقط" : "Bank Muscat"
        case .alizz:              return isArabic ? "بنك العز الإسلامي" : "Alizz Islamic Bank"
        case .meethaq:            return isArabic ? "ميثاق" : "Meethaq"
        case .bankNizwa:          return isArabic ? "بنك نزوى" : "Bank Nizwa"
        case .dhofar:             return isArabic ? "بنك ظفار" : "Bank Dhofar"
        case .soharInternational: return isArabic ? "صحار الدولي" : "Sohar International"
        case .thawani:            return isArabic ? "ثواني" : "Thawani"
        case .omanNet:            return isArabic ? "عُمان نت" : "OmanNet"
        case .other:              return isArabic ? "أخرى / غير مدرج" : "Other / not listed"
        case .unknown:            return isArabic ? "غير معروف" : "Unknown"
        }
    }

    /// Resolves a raw `bankId` (as carried by `ParseResult.bankId`, or any equivalent stored/parsed bank
    /// identifier) to its typed `Institution`, defaulting to `.unknown` for `nil` or any unrecognized
    /// string. Never returns `nil` — this is the canonical seam for turning "the bank wasn't resolved"
    /// into an honest, always-displayable value instead of a blank field. Callers that currently do
    /// `if let bank { show bank } else { show nothing }` should call this unconditionally instead.
    public static func resolve(bankId: String?) -> Institution {
        guard let bankId, let match = Institution(rawValue: bankId) else { return .unknown }
        return match
    }

    /// Last-4 assist (feature request, 2026-07-31) — best-effort resolution of a user-typed `Account
    /// .bankName` (a free-text field in `AccountEditView`, not a picker) to its `Institution`, by matching
    /// against the SAME bilingual names `localizedName` produces — so an account named "Bank Muscat" or
    /// "بنك مسقط" resolves the same way a parsed message's `bankId` would. Case/whitespace-insensitive.
    ///
    /// Falls back to `.unknown` for anything that isn't one of the launch institutions (a custom name, a
    /// typo, or a genuinely different bank) — never a guess. This is deliberately conservative: it only
    /// needs to be right for the exact launch-bank names the placeholder/onboarding copy already teaches
    /// users to type; an unresolved institution simply can't be used for cross-bank last-4 disambiguation
    /// (`AccountReferenceAttributor` requires a resolved institution on both the message and the account).
    public static func resolve(accountBankName: String?) -> Institution {
        guard let trimmed = accountBankName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else { return .unknown }
        if trimmed == "bank meethaq" { return .meethaq }
        return Institution.allCases.first { institution in
            guard institution != .other, institution != .unknown else { return false }
            return institution.localizedName(locale: Locale(identifier: "en")).lowercased() == trimmed
                || institution.localizedName(locale: Locale(identifier: "ar")).lowercased() == trimmed
        } ?? .unknown
    }

    /// `true` for every case backed by a real, matchable `BankTemplate` — i.e. safe to use for sender
    /// resolution / template-registry lookups. `.other` and `.unknown` are labels only: no shipped
    /// `BankTemplate.bankId` is ever `"other"` or `"unknown"` (see `InstitutionTests`), so neither case
    /// can be selected by template lookup or change which regex runs.
    public var isKnownBankTemplate: Bool {
        switch self {
        case .other, .unknown: return false
        default: return true
        }
    }
}

/// Complete output of one parsing pass on a raw message.
///
/// Carries both the raw source and every extracted field with its individual confidence.
/// `overallConfidence` is derived from the three fields that are always required for a valid
/// transaction (amount, direction, date) — the weakest link sets the overall score and level.
public struct ParseResult: Hashable, Codable, Sendable {
    public let rawMessage: String
    public let senderId: String?     // originating sender, e.g. "BankMuscat-OM" (SMS sender name)
    public let bankId: String?       // resolved internal bank identifier
    public let importSource: ImportSource

    // Extracted fields — each carries its own confidence.
    public let amount: ParsedField<Money>
    public let direction: ParsedField<TransactionDirection>
    public let date: ParsedField<Date>
    public let merchant: ParsedField<String>
    public let accountRef: ParsedField<String>   // card/account reference parsed from message
    public let balance: ParsedField<Money>       // post-transaction balance, if present

    /// Settlement state of the event (v0.13.8). `.posted` for an ordinary money movement; `.declined`
    /// for a rejected attempt (templates leave amount/direction absent so it is suppressed, never stored
    /// as a phantom debit); `.reversed` for a reversal stored as the opposite direction. Defaults to
    /// `.posted` so every existing construction site is unchanged.
    public let status: TransactionStatus

    /// Suggested category id + its confidence. **Not** produced by deterministic templates — they
    /// leave it absent/low (uncategorized). The optional premium AI step (v0.7.1) fills it in; with
    /// AI off it stays `(nil, .low)`, exactly the pre-Stage-7 behaviour. It is a *suggestion*: the
    /// category is advisory, applied only to improve an absent/low-confidence category, never to
    /// override a confident one.
    public let category: ParsedField<UUID>

    /// NF-028 — how this parse was recognized (sender-routed template vs. generic vs. heuristic vs. AI).
    /// A deterministic diagnostic stamp, **not** behaviour: it never enters confidence math and never
    /// overrides any field. Defaults to `.unknown` so every existing construction site is unchanged;
    /// `ParsingEngine` stamps the real value via `withProvenance(_:)` on each parse path.
    public let provenance: ParseProvenance

    /// Fields this parse could NOT recover. Empty for a complete parse. Scaffolding for the layered
    /// parser rewrite (docs/Plans/2026-07-27-layered-parser-spec.md) — drives the future review row's
    /// focus target and the AI request's `missing` array. Additive: defaults to `[]` so every existing
    /// construction site compiles unchanged, and no current parse path populates it.
    public let missingFields: Set<ParsedFieldKind>

    /// FIX 7(b) — `true` when `KeywordLayer` (L2) saw a decline/failed/cancelled marker ELSEWHERE in the
    /// message, far enough from the resolved verb that it did not withhold direction outright (that
    /// adjacent case still yields `nil` from the whole parse, per A-2), but close enough to the
    /// transaction that a human should confirm this alert actually settled rather than being silently
    /// trusted as an ordinary posted transaction (spec §4, L2). Additive: defaults to `false` so every
    /// existing construction site compiles unchanged; only the layered heuristic path
    /// (`HeuristicParser.parseLayered`) ever sets it `true`.
    public let needsDeclineConfirmation: Bool

    /// PERF-034 — cached `overallConfidence`, computed once at construction. The min-across-required-
    /// fields derivation is pure (a function of the three required fields, all immutable `let`s), so it
    /// is safe to memoise. Excluded from `Codable` (see `CodingKeys`) to keep the wire format unchanged;
    /// it is recomputed on decode via the delegating `init(from:)`. Included in synthesized `Hashable`/
    /// `Equatable`, which is harmless: it is a deterministic function of already-compared fields.
    private let cachedOverallConfidence: Confidence

    /// Pure derivation of overall confidence: minimum score across the three required fields, mapped to
    /// a level by the 0.8 / 0.5 thresholds. Factored out so `init` can populate the cache.
    private static func deriveOverallConfidence(
        amount: ParsedField<Money>,
        direction: ParsedField<TransactionDirection>,
        date: ParsedField<Date>
    ) -> Confidence {
        let required = [amount.confidence, direction.confidence, date.confidence]
        let minScore = required.map(\.score).min() ?? 0.0
        let level: ConfidenceLevel
        switch minScore {
        case 0.8...: level = .high
        case 0.5...: level = .medium
        default:     level = .low
        }
        return Confidence(level: level, score: minScore)
    }

    public init(
        rawMessage: String,
        senderId: String? = nil,
        bankId: String? = nil,
        importSource: ImportSource,
        amount: ParsedField<Money>,
        direction: ParsedField<TransactionDirection>,
        date: ParsedField<Date>,
        merchant: ParsedField<String> = ParsedField(value: nil, confidence: .low),
        accountRef: ParsedField<String> = ParsedField(value: nil, confidence: .low),
        balance: ParsedField<Money> = ParsedField(value: nil, confidence: .low),
        category: ParsedField<UUID> = ParsedField(value: nil, confidence: .low),
        status: TransactionStatus = .posted,
        provenance: ParseProvenance = .unknown,
        missingFields: Set<ParsedFieldKind> = [],
        needsDeclineConfirmation: Bool = false
    ) {
        self.rawMessage = rawMessage
        self.senderId = senderId
        self.bankId = bankId
        self.importSource = importSource
        self.amount = amount
        self.direction = direction
        self.date = date
        self.merchant = merchant
        self.accountRef = accountRef
        self.balance = balance
        self.category = category
        self.status = status
        self.provenance = provenance
        self.missingFields = missingFields
        self.needsDeclineConfirmation = needsDeclineConfirmation
        self.cachedOverallConfidence = Self.deriveOverallConfidence(
            amount: amount, direction: direction, date: date
        )
    }

    /// PERF-034 — explicit `CodingKeys` (excludes `cachedOverallConfidence`) plus a delegating
    /// `init(from:)` so the derived cache never touches the wire format and is recomputed on decode.
    /// `encode(to:)` stays synthesized over these keys, so the encoded shape is byte-identical to the
    /// previous fully-synthesized `Codable`. Decode leniency mirrors the old synthesis exactly:
    /// `senderId` / `bankId` are optional (decodeIfPresent), every other field is required.
    /// `missingFields` is decoded with `decodeIfPresent … ?? []` — a payload written by an older build
    /// has no such key and must not fail to decode.
    private enum CodingKeys: String, CodingKey {
        case rawMessage, senderId, bankId, importSource
        case amount, direction, date, merchant, accountRef, balance
        case status, category, provenance, missingFields, needsDeclineConfirmation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            rawMessage: try c.decode(String.self, forKey: .rawMessage),
            senderId: try c.decodeIfPresent(String.self, forKey: .senderId),
            bankId: try c.decodeIfPresent(String.self, forKey: .bankId),
            importSource: try c.decode(ImportSource.self, forKey: .importSource),
            amount: try c.decode(ParsedField<Money>.self, forKey: .amount),
            direction: try c.decode(ParsedField<TransactionDirection>.self, forKey: .direction),
            date: try c.decode(ParsedField<Date>.self, forKey: .date),
            merchant: try c.decode(ParsedField<String>.self, forKey: .merchant),
            accountRef: try c.decode(ParsedField<String>.self, forKey: .accountRef),
            balance: try c.decode(ParsedField<Money>.self, forKey: .balance),
            category: try c.decode(ParsedField<UUID>.self, forKey: .category),
            status: try c.decode(TransactionStatus.self, forKey: .status),
            provenance: try c.decode(ParseProvenance.self, forKey: .provenance),
            missingFields: try c.decodeIfPresent(Set<ParsedFieldKind>.self, forKey: .missingFields) ?? [],
            needsDeclineConfirmation: try c.decodeIfPresent(Bool.self, forKey: .needsDeclineConfirmation) ?? false
        )
    }

    /// A copy of this result with a different category field. Used by the engine's optional AI
    /// categorization step (v0.7.1) to attach a suggestion without disturbing any other field.
    public func withCategory(_ category: ParsedField<UUID>) -> ParseResult {
        ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: importSource,
            amount: amount,
            direction: direction,
            date: date,
            merchant: merchant,
            accountRef: accountRef,
            balance: balance,
            category: category,
            status: status,
            provenance: provenance,
            missingFields: missingFields,
            needsDeclineConfirmation: needsDeclineConfirmation
        )
    }

    /// NF-028 — a copy stamped with a parse-path provenance tag. Additive: it touches only the
    /// `provenance` field, leaving every extracted value and confidence exactly as-is, so the engine
    /// can label each parse path without affecting any deterministic output. Idempotent and order-
    /// independent (stamping is just an assignment).
    public func withProvenance(_ provenance: ParseProvenance) -> ParseResult {
        ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: importSource,
            amount: amount,
            direction: direction,
            date: date,
            merchant: merchant,
            accountRef: accountRef,
            balance: balance,
            category: category,
            status: status,
            provenance: provenance,
            missingFields: missingFields,
            needsDeclineConfirmation: needsDeclineConfirmation
        )
    }

    /// A copy overriding any subset of the required fields (amount / direction / date); a `nil`
    /// argument keeps the existing field. Used by AI extraction validation (v0.7.2) to adjust a
    /// field's *confidence* — raise on agreement, lower on disagreement — while preserving its
    /// extracted value. AI never overwrites what regex produced; only the confidence moves.
    public func replacingRequiredFields(
        amount: ParsedField<Money>? = nil,
        direction: ParsedField<TransactionDirection>? = nil,
        date: ParsedField<Date>? = nil
    ) -> ParseResult {
        ParseResult(
            rawMessage: rawMessage,
            senderId: senderId,
            bankId: bankId,
            importSource: importSource,
            amount: amount ?? self.amount,
            direction: direction ?? self.direction,
            date: date ?? self.date,
            merchant: merchant,
            accountRef: accountRef,
            balance: balance,
            category: category,
            status: status,
            provenance: provenance,
            missingFields: missingFields,
            needsDeclineConfirmation: needsDeclineConfirmation
        )
    }

    /// A copy with the three required fields raised to **high** confidence (values preserved). Used by
    /// balance reconciliation (v0.13.7): when `prior_balance ∓ amount` equals the message's stated balance,
    /// the amount/direction are mathematically corroborated, so the parse is trusted and auto-accepted.
    ///
    /// LP-5 (spec §3.3): refuses to boost a result that is still missing one of the three REQUIRED fields
    /// (`ParsedFieldKind.required`) — otherwise a salvage-tier partial (L4) could be promoted straight past
    /// review by a reconciliation coincidence built on a `nil` value. A result with every required field
    /// already present is unaffected; this only guards the (new, LP-5) case where `missingFields` is
    /// non-empty on a required field.
    public func boostedToHigh() -> ParseResult {
        guard missingFields.isDisjoint(with: ParsedFieldKind.required) else { return self }
        return replacingRequiredFields(
            amount:    ParsedField(value: amount.value,    confidence: .high),
            direction: ParsedField(value: direction.value, confidence: .high),
            date:      ParsedField(value: date.value,      confidence: .high)
        )
    }

    /// Derived confidence: minimum score across the three required fields (amount, direction, date).
    /// The weakest required field sets the overall quality — a transaction with an uncertain amount
    /// is a low-confidence result regardless of how confident we are about the date.
    ///
    /// PERF-034 — returns the value computed once at construction (see `cachedOverallConfidence`)
    /// instead of recomputing on every access. Result is identical to the previous derivation.
    public var overallConfidence: Confidence { cachedOverallConfidence }

    /// True when all three required fields were extracted.
    public var hasRequiredFields: Bool {
        amount.isExtracted && direction.isExtracted && date.isExtracted
    }
}
