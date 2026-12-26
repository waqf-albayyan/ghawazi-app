// Dry-run, per-field parse preview for the test-drive (v0.7.9) — deterministic only, never persisted.
import Foundation

/// What the parse test-drive shows for one pasted message: which deterministic layer matched and the
/// value it pulled for each field. Built **without** AI and **without** touching the store — it is a
/// pure preview the user inspects (and corrects), exactly the "test the filtering system" surface.
public struct ParsePreview: Equatable, Sendable {

    /// Which deterministic layer produced the result (or none).
    /// FIX 7(e): `.generic` added — the real `ParsingEngine.parseBeforeAIFallback` tries the anchored,
    /// bank-agnostic `GenericBankTemplate` tier BETWEEN the precise bank templates and the positional
    /// `HeuristicParser`; `DryRunParser.preview` previously skipped straight from templates to heuristic,
    /// so a message the real pipeline recovered via the generic tier showed as "unrecognised" in the
    /// test-drive. NOTE (report-only, out of this file's ownership): `ParseTestDriveView.layerLabel(_:)`
    /// switches over this enum WITHOUT a `default:` — it needs a `case .generic:` arm added (see this
    /// task's final report) or it will fail to compile against this new case.
    public enum Layer: String, Sendable { case custom, template, generic, heuristic, none }

    public struct Field: Equatable, Sendable, Identifiable {
        public let label: String
        public let value: String?
        public var id: String { label }
        public var isFound: Bool { value != nil }
    }

    public let layer: Layer
    public let bankId: String?
    public let confidence: ConfidenceLevel?
    public let fields: [Field]
    /// The underlying result (nil when nothing matched) — the test-drive uses it to seed a corrected
    /// `CustomTemplate.Confirmed` and to defer to AI.
    public let result: ParseResult?

    public var isRecognized: Bool { result?.hasRequiredFields == true }

    static func make(_ result: ParseResult, layer: Layer) -> ParsePreview {
        ParsePreview(
            layer: layer,
            bankId: result.bankId,
            confidence: result.overallConfidence.level,
            fields: fields(from: result),
            result: result
        )
    }

    static let unrecognized = ParsePreview(
        layer: .none, bankId: nil, confidence: nil,
        fields: fields(from: nil), result: nil
    )

    private static func fields(from result: ParseResult?) -> [Field] {
        [
            Field(label: "Direction", value: result?.direction.value.map { $0 == .debit ? "Debit" : "Credit" }),
            Field(label: "Amount",    value: result?.amount.value?.formatted()),
            Field(label: "Date",      value: result?.date.value.map(Self.dateString)),
            Field(label: "Merchant",  value: result?.merchant.value),
            Field(label: "Account",   value: result?.accountRef.value),
            Field(label: "Balance",   value: result?.balance.value?.formatted())
        ]
    }

    nonisolated(unsafe) private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Muscat")
        f.dateFormat = "dd/MM/yyyy HH:mm"
        return f
    }()

    static func dateString(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}

/// Runs the **deterministic** parse layers in priority order (custom → bank template → heuristic) and
/// reports which one matched. No AI, no persistence — the test-drive's dry-run engine. Deferring to AI
/// when this returns `.none` is the caller's separate, explicit step.
public struct DryRunParser: Sendable {

    public let customTemplates: [CustomTemplate]
    public let templates: [BankTemplate]
    public let heuristic: HeuristicParser
    /// FIX 7(e): the anchored, bank-agnostic tier — tried between the precise bank templates and the
    /// positional heuristic, exactly where `ParsingEngine.parseBeforeAIFallback` tries it. Stateless, so
    /// one shared instance (mirrors `heuristic`/`engine`).
    private let genericTemplate = GenericBankTemplate()
    /// PERF-101: the deterministic engine (with its `SenderResolver` + template copy) is built **once**
    /// here, not per `preview` call — so a test-drive keystroke/paste reuses it instead of allocating a
    /// fresh engine + resolver each time. Only `parseDeterministically` is used (no AI, no store).
    private let engine: ParsingEngine

    public init(customTemplates: [CustomTemplate], templates: [BankTemplate], heuristic: HeuristicParser = HeuristicParser()) {
        self.customTemplates = customTemplates
        self.templates = templates
        self.heuristic = heuristic
        self.engine = ParsingEngine(templates: templates)
    }

    /// FIX 7(e): mirrors `ParsingEngine.parseBeforeAIFallback`'s tier order EXACTLY (custom → bank
    /// template → OTP/promo classifier → generic anchored tier → positional heuristic), so the test-drive
    /// never shows "unrecognised" for a message the real ingestion pipeline would actually parse — which
    /// previously skipped the generic tier entirely and could seed a wrong/redundant `CustomTemplate` from
    /// that false negative.
    public func preview(_ rawMessage: String, senderId: String? = nil, source: ImportSource = .manual) -> ParsePreview {
        // A rejected template can still match a looser tier. Apply the ingestion date policy
        // before a custom, generic or heuristic result can seed a correction.
        func checked(_ result: ParseResult, layer: ParsePreview.Layer) -> ParsePreview {
            guard engine.acceptsAlertDate(result.date.value, in: rawMessage, source: source) else { return .unrecognized }
            return .make(result, layer: layer)
        }
        if let r = customTemplates.lazy.compactMap({ $0.extract(rawMessage: rawMessage, senderId: senderId, source: source) }).first {
            return checked(r, layer: .custom)
        }
        if let r = engine.parseDeterministically(rawMessage: rawMessage, senderId: senderId, source: source) {
            return .make(r, layer: .template)
        }
        // Mirror `ParsingEngine.parse`: before the *fuzzy* tiers (generic, then heuristic) can fabricate a
        // transaction, suppress clear OTP/promo/marketing messages (the precise custom/template tiers
        // above are never second-guessed). Without this gate the test-drive would show a fuzzy "transaction"
        // the real pipeline rejects — misleading the user and seeding a bad `CustomTemplate`.
        if MessageClassifier.isLikelyNonTransaction(rawMessage) { return .unrecognized }
        // FIX 7(e): the generic anchored tier — previously skipped here entirely, so a drifted/not-yet-
        // templated message the real pipeline recovers via this tier showed as "unrecognised" in the
        // test-drive. `bankId` mirrors `ParsingEngine`'s own PERF-104 resolve-once: known-sender drift
        // attribution, `nil` for an unknown/absent sender (never guessed from content).
        let bankId = engine.resolver.bankId(forSenderId: senderId)
        if let r = genericTemplate.parse(rawMessage: rawMessage, senderId: senderId, source: source, bankId: bankId) {
            return checked(r, layer: .generic)
        }
        if let r = heuristic.parse(rawMessage: rawMessage, senderId: senderId, source: source) {
            return checked(r, layer: .heuristic)
        }
        return .unrecognized
    }
}
