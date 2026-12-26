// Task 74 — the deterministic engine behind the guided first-parse moment.
//
// Runs the user's pasted bank message through the SAME shipped bank templates as the live ingestion
// pipeline, then through the anchored generic template as a fallback — deterministic-only, NO AI, NO
// persistence. This is a demonstration of what auto-input will do, so what the user sees here is exactly
// what the parser produces. Pure and offline; trivially unit-testable.
import Foundation

/// The display-ready outcome of a guided parse: either the extracted fields, or "unrecognized".
public enum GuidedParseOutcome: Equatable, Sendable {
    /// One labeled field for the result card (label + already-formatted value), in display order.
    public struct Field: Equatable, Sendable {
        public let label: String
        public let value: String
        public init(label: String, value: String) { self.label = label; self.value = value }
    }

    case parsed([Field])
    case unrecognized
}

/// Parses a single pasted message with the deterministic templates only. Mirrors the template list the
/// `ForwardMessageIntent` uses, then falls back to the generic anchored template, so the guided moment
/// and the real pipeline agree on what is recognizable.
public enum GuidedFirstParse {

    /// The Oman-first templates, in the same order as the live ingestion path.
    ///
    /// PE-031: built once as a shared `static let` instead of a computed `var` that re-allocated all
    /// seven stateless bank-template structs on every read (`parse`, `ParsingSelfCheck.engine`, and other
    /// callers all read this). The templates are immutable `Sendable` structs, so a single shared array is
    /// safe to reuse. (Same fix PERF-02 applied to `IngestionComposition.launchTemplates`; PE-032 will
    /// hoist one canonical set shared across the self-check / guided / live paths.)
    static let templates: [any BankTemplate] = [
        BankMuscatTemplate(), AlizzTemplate(), MeethaqTemplate(),
        BankNizwaTemplate(), DhofarTemplate(), SoharInternationalTemplate(),
        ThawaniTemplate(), OmanNetBillTemplate()  // F1: utility/ROP/gov bill SMS → deterministic tier
    ]

    /// The layered positional/keyword heuristic (L1–L4) — the live pipeline's LAST deterministic tier,
    /// and the one that recovers a message no bank template and no anchored generic shape matched (an
    /// alert that names no institution, a drifted layout, a forwarded body). Stateless, so one shared
    /// instance, mirroring `templates` above.
    static let heuristic = HeuristicParser()

    /// The template tier, run through the live engine rather than a first-match loop of our own. When a
    /// sender-less message matches more than one template's shape, `parseDeterministically` picks the
    /// **best** result (highest required-field confidence, then most optional fields) — "first in the
    /// array" is an accident of ordering, and picking differently from the live path is exactly the kind
    /// of preview/save divergence this file exists to avoid. Built once (PE-031/PERF-101 reasoning).
    /// Only the deterministic entry point is used: no AI client, no store, no network.
    static let engine = ParsingEngine(templates: templates)

    /// Parse `message` through the **same deterministic tiers, in the same order, with the same
    /// acceptance bar** as the live ingestion path: user-taught custom templates → bank templates →
    /// OTP/promo classifier → anchored generic template → layered heuristic. Returns `.unrecognized` only
    /// when every tier declined. Deterministic, offline, no side effects.
    ///
    /// Things this preview used to get wrong, both of which made it claim "couldn't read that" for
    /// messages the Save button then happily stored:
    ///
    ///   1. **It stopped at the generic template.** `IngestionComposition.DynamicParser` runs
    ///      `HeuristicParser` after it, so any message with no recognisable institution or bank layout —
    ///      exactly the case this tier exists for — was previewed as unreadable and ingested fine.
    ///   2. **It required a date.** `hasRequiredFields` is amount + direction + date, but
    ///      `IngestionService.makeTransaction` only ever requires **amount + direction**; a dateless
    ///      alert (the Bank Nizwa Arabic deposit family, and most Arabic credit alerts) is stored with the
    ///      receipt time and routed to review. Balance, account, merchant, institution and date are all
    ///      optional — inferred from the message when it carries them, filled in or left blank when not.
    ///   3. **FIX 7(e): it skipped custom templates entirely.** `IngestionComposition.DynamicParser`
    ///      tries user-taught `CustomTemplate`s (plus Advanced field-mapping presets, compiled to
    ///      `CustomTemplate`s) BEFORE even the built-in bank templates — the most specific signal available
    ///      — but this preview never consulted them, so a message a user's own taught template recognizes
    ///      still previewed as unreadable.
    ///
    /// The classifier gate closes the divergence in the other direction: the generic tier alone would
    /// happily read a promo ("win up to 5.000 OMR…") as a debit, which the live engine rejects before any
    /// fuzzy tier runs.
    public static func parse(_ message: String, locale: Locale = .current) -> GuidedParseOutcome {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unrecognized }

        // FIX 7(e): user-taught templates first — the most specific signal, mirroring
        // `IngestionComposition.DynamicParser.parse`. Read FRESH on every call (not cached), so a template
        // taught moments ago is reflected on the very next guided-parse keystroke, matching the live
        // path's own fresh-per-parse read.
        let customTemplates = CustomTemplateStore.load() + FieldMappingPresetStore.templates()
        if let result = customTemplates.lazy
                .compactMap({ $0.extract(rawMessage: trimmed, senderId: nil, source: .manual) }).first,
           isCapturable(result) {
            return outcome(from: result, locale: locale)
        }

        // Bank templates next (sender is unknown in the guided paste flow, so pass nil). A precise
        // template match is never second-guessed by the classifier below — same rule as `ParsingEngine`.
        if let result = engine.parseDeterministically(rawMessage: trimmed, senderId: nil, source: .manual),
           isCapturable(result) {
            return outcome(from: result, locale: locale)
        }
        // Before the *fuzzy* tiers can fabricate a transaction, suppress clear OTP/promo/marketing text —
        // the same guard `ParsingEngine.parseBeforeAIFallback` applies at this exact point.
        if MessageClassifier.isLikelyNonTransaction(trimmed) { return .unrecognized }
        // Generic anchored tier.
        if let result = GenericBankTemplate().parse(rawMessage: trimmed, senderId: nil, source: .manual, bankId: nil),
           isCapturable(result) {
            return outcome(from: result, locale: locale)
        }
        // Layered heuristic — the broadest tier, and the one that reads an institution-less message.
        if let result = heuristic.parse(rawMessage: trimmed, senderId: nil, source: .manual),
           isCapturable(result) {
            return outcome(from: result, locale: locale)
        }
        return .unrecognized
    }

    /// The preview's acceptance bar, deliberately identical to `IngestionService.makeTransaction`'s:
    /// **amount and direction**, nothing more. Keeping the two in lockstep is the whole point — a preview
    /// that says "couldn't read this" about a message the very next tap stores is worse than no preview.
    static func isCapturable(_ result: ParseResult) -> Bool {
        result.amount.value != nil && result.direction.value != nil
    }

    /// Map a `ParseResult` to display fields (amount, direction, date, and merchant when present).
    private static func outcome(from result: ParseResult, locale: Locale) -> GuidedParseOutcome {
        var fields: [GuidedParseOutcome.Field] = []
        if let money = result.amount.value {
            fields.append(.init(
                label: NSLocalizedString("onboarding.firstParse.field.amount", comment: ""),
                // Honour this function's own `locale` (the date row already does) instead of silently
                // reading `.current`; production passes `.current` by default, so the shipped rendering
                // is unchanged, and a caller/test that names a locale now gets what it asked for.
                value: money.displayString(locale: locale, showCode: true)
            ))
        }
        if let direction = result.direction.value {
            let key = direction == .debit ? "onboarding.firstParse.direction.debit"
                                           : "onboarding.firstParse.direction.credit"
            fields.append(.init(
                label: NSLocalizedString("onboarding.firstParse.field.direction", comment: ""),
                value: NSLocalizedString(key, comment: "")
            ))
        }
        // The date is OPTIONAL (see `parse`). When the message carries none, show the value ingestion
        // will actually store — the receipt time — marked as assumed, rather than silently omitting the
        // row and leaving the user to guess what date the saved transaction will get.
        do {
            let formatter = DateFormatter()
            formatter.locale = locale
            // SYS-26: format in the reporting timezone (Asia/Muscat), matching the zone the parser
            // resolves dates in and the rest of the app displays them in, so a Muscat-stated time
            // doesn't render shifted for a traveller whose device is in another zone.
            formatter.timeZone = ReportingService.reportCalendar.timeZone
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            let text = formatter.string(from: result.date.value ?? Date())
            fields.append(.init(
                label: NSLocalizedString("onboarding.firstParse.field.date", comment: ""),
                value: result.date.value != nil
                    ? text
                    : String(format: NSLocalizedString("onboarding.firstParse.date.assumed", comment: ""), text)
            ))
        }
        if let merchant = result.merchant.value, !merchant.isEmpty {
            fields.append(.init(
                label: NSLocalizedString("onboarding.firstParse.field.merchant", comment: ""),
                value: merchant
            ))
        }
        return fields.isEmpty ? .unrecognized : .parsed(fields)
    }
}
