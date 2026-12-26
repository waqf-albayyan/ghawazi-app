// Scaffolding for the layered HeuristicParser rewrite (docs/Plans/2026-07-27-layered-parser-spec.md).
// Internal-only: LayeredParse never crosses the parser boundary. HeuristicParser converts it to a
// ParseResult at the end (once the layers land — nothing constructs this type yet in this commit).
import Foundation

/// One field's value plus the layer that produced it.
struct LayeredField<T: Codable & Hashable & Sendable>: Hashable, Sendable {
    let value: T
    let layer: ParseLayer
    /// UTF-16 offset of the capture in the normalized message. L3's order constraint reads this;
    /// L4 uses it for diagnostics. Not persisted.
    let position: Int

    var parsedField: ParsedField<T> { ParsedField(value: value, confidence: layer.confidence) }
}

/// The shared, once-computed context every layer reads from. `dateBlanked` belongs here — the single
/// largest cause of a stray date component being read as a balance/amount is an extractor searching the
/// raw string instead of the date-blanked one, so putting it in the shared context makes the correct
/// string the default.
struct ParseContext {
    let raw: String
    let normalized: String        // TemplateRegex.normalize(raw)
    let folded: String            // TemplateRegex.foldArabicForMatch(normalized)
    let dateBlanked: String       // date components masked out of `normalized`
    let senderId: String?
    let resolvedBankId: String?   // from SenderResolver, may be nil
}

/// Mutable accumulator threaded through L1 → L4. A later layer may only FILL an empty slot; it can
/// never overwrite a value an earlier (higher-precision) layer already set. `fill` enforces that — it
/// is the single invariant the whole cascade rests on.
///
/// Typed per-field `fill…` methods rather than a `WritableKeyPath`-based single `fill`: the layers live
/// in separate files, and a `WritableKeyPath` formed against a `private(set)` property from another file
/// would be read-only and fail to compile. This is more lines and no cleverness, which is the right
/// trade for the one invariant the cascade rests on.
struct LayeredParse {
    private(set) var amount: LayeredField<Money>?
    private(set) var direction: LayeredField<TransactionDirection>?
    private(set) var date: LayeredField<Date>?
    private(set) var merchant: LayeredField<String>?
    private(set) var accountRef: LayeredField<String>?
    private(set) var balance: LayeredField<Money>?
    private(set) var institution: LayeredField<String>?   // resolved bankId

    /// Non-fatal signals a layer can raise without changing a value.
    var needsDeclineConfirmation = false   // a decline cue was seen OUTSIDE the transaction clause
    var isReversal = false                 // a predicative reversal cue was seen

    // One `fill` per field. Each is a no-op when the slot is already taken or the candidate is nil —
    // that no-op IS the never-overwrite invariant, and it is what the per-layer tests assert.
    mutating func fillAmount(_ c: LayeredField<Money>?)                     { if amount == nil, let c { amount = c } }
    mutating func fillDirection(_ c: LayeredField<TransactionDirection>?)  { if direction == nil, let c { direction = c } }
    mutating func fillDate(_ c: LayeredField<Date>?)                       { if date == nil, let c { date = c } }
    mutating func fillMerchant(_ c: LayeredField<String>?)                 { if merchant == nil, let c { merchant = c } }
    mutating func fillAccountRef(_ c: LayeredField<String>?)               { if accountRef == nil, let c { accountRef = c } }
    mutating func fillBalance(_ c: LayeredField<Money>?)                   { if balance == nil, let c { balance = c } }
    mutating func fillInstitution(_ c: LayeredField<String>?)              { if institution == nil, let c { institution = c } }

    var missingFields: Set<ParsedFieldKind> {
        var out: Set<ParsedFieldKind> = []
        if amount == nil      { out.insert(.amount) }
        if direction == nil   { out.insert(.direction) }
        if date == nil        { out.insert(.date) }
        if merchant == nil    { out.insert(.merchant) }
        if accountRef == nil  { out.insert(.accountRef) }
        if balance == nil     { out.insert(.balance) }
        if institution == nil { out.insert(.institution) }
        return out
    }

    var hasRequired: Bool { amount != nil && direction != nil && date != nil }
}
