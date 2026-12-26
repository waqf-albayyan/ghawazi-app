// A conservative deterministic guard that flags OTP / promo / marketing messages — false-positive control.
import Foundation

/// Recognises messages that are clearly **not transactions** (one-time passwords, verification codes,
/// marketing/promos) so the *fuzzy* parsing paths don't fabricate a transaction from them (v0.13.7).
///
/// WHY ONLY THE FUZZY PATHS. A precise bank `BankTemplate` (or a user `CustomTemplate`) only matches its
/// own exact layout, so it already declines an OTP — and it is the most trustworthy signal, so the engine
/// never lets this classifier override a precise match. The risk is the **heuristic** + **AI fallback**:
/// a promo like "اربح حتى 5.000 ر.ع … 31/12/2026" carries a decimal, a date, and a keyword, so the
/// positional heuristic could mistake it for a debit. This classifier short-circuits exactly that case.
///
/// CONSERVATIVE BY DESIGN. It keys only on **strong, unambiguous** markers a real transaction alert never
/// carries (a debit alert doesn't say "verification code" or "اربح"). It deliberately avoids the
/// transaction-ambiguous word خصم (which means both *discount* and *deduction*), so a real "خصم 5.000"
/// debit is never suppressed. Pure, offline, deterministic.
enum MessageClassifier {

    /// One-time-password / verification markers. These never appear in a genuine transaction alert.
    /// **Word-bounded regex** (M-1) — not bare substrings — so a marker only matches a standalone
    /// occurrence, never a fragment inside an unrelated longer word. PERF-102: pre-folded **once**
    /// (`static let`) so the per-message check compares folded-vs-folded with no per-call fold of the
    /// literals. The message is still folded (Arabic letter-variant tolerance), so a vocalised/variant
    /// spelling still matches — values are unchanged because every marker is already in plain (folded)
    /// form.
    // Internal (not private) so `CueMatchingDisciplineTests` (M-1) can enumerate this list directly and
    // assert no marker matches inside a longer, unrelated word.
    static let otpMarkers: [String] = [
        #"\botp\b"#, #"\bone-time password\b"#, #"\bone time password\b"#, #"\bverification code\b"#,
        #"\bsecurity code\b"#, #"\bdo not share\b"#, #"\bcode is\b"#, #"\blogin code\b"#, #"\bpasscode\b"#,
        #"\bauthentication code\b"#, #"\bauth code\b"#, #"\bdo not disclose\b"#, #"\bnever share\b"#,
        #"\bرمز التحقق\b"#, #"\bرمز الدخول\b"#, #"\bرمز التفعيل\b"#, #"\bكلمة المرور\b"#, #"\bلا تشارك\b"#, #"\bلا تفصح\b"#,
        #"\bرمز التأكيد\b"#, #"\bالرمز السري\b"#,
    ].map(TemplateRegex.foldArabicForMatch)

    /// Marketing / promo markers chosen to be unambiguous (none is a transaction verb). Note خصم is
    /// excluded on purpose — see the type doc. Word-bounded (M-1) like `otpMarkers`, except "% off" —
    /// `%` is never a word character, so a leading `\b` would refuse to match its own realistic usage
    /// ("50% off": the boundary the regex engine needs sits between the digit and `%`, not before it) —
    /// left as a plain literal, whose `%` is already distinctive enough not to collide with anything else.
    /// PERF-102: pre-folded once (see `otpMarkers`).
    static let promoMarkers: [String] = [
        #"\bcongratulations\b"#, #"\byou have won\b"#, #"\byou won\b"#, #"\bwin up to\b"#, #"\bapply now\b"#, #"\blimited offer\b"#,
        #"\bvoucher\b"#, #"\bpromo code\b"#, "% off", #"\bcashback offer\b"#, #"\bexclusive offer\b"#, #"\bclick here\b"#,
        #"\bspecial offer\b"#, #"\boffer ends\b"#, #"\byou have been selected\b"#, #"\bterms and conditions apply\b"#,
        #"\bمبروك\b"#, #"\bتهانينا\b"#, #"\bاربح\b"#, #"\bاربح حتى\b"#, #"\bقدم الان\b"#, #"\bعرض حصري\b"#, #"\bعرض خاص\b"#, #"\bقسيمة\b"#, #"\bكوبون\b"#,
        #"\bعرض محدود\b"#, #"\bلفتره محدوده\b"#,   // pre-fold spellings of عرض محدود / لفترة محدودة (ة → ه)
    ].map(TemplateRegex.foldArabicForMatch)

    /// True when the message looks like an OTP/promo rather than a transaction. Folds Arabic for match so
    /// vocalised/variant spellings still hit; the keyword arrays are pre-folded (PERF-102).
    static func isLikelyNonTransaction(_ rawMessage: String) -> Bool {
        isLikelyNonTransaction(folded: TemplateRegex.foldArabicForMatch(TemplateRegex.normalize(rawMessage)))
    }

    /// PERF-13: classify from **already-folded** text, so the engine can fold the message once and share
    /// that with the downstream heuristic instead of each path re-folding the same message. `folded` must
    /// be `foldArabicForMatch(normalize(rawMessage))`, so the verdict is identical.
    static func isLikelyNonTransaction(folded: String) -> Bool {
        func matchesAny(_ patterns: [String]) -> Bool {
            patterns.contains { TemplateRegex.contains(folded, pattern: $0, alreadyNormalized: true) }
        }
        return matchesAny(otpMarkers) || matchesAny(promoMarkers)
    }
}
