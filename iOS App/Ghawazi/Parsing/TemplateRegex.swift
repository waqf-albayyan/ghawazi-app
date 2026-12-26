// Shared, format-agnostic regex extraction helpers used by every bank template.
import Foundation
import os

/// Small toolbox of deterministic field extractors shared across `BankTemplate`s.
///
/// Each bank template (`BankMuscatTemplate`, `AlizzTemplate`, …) differs only in *which* regex
/// patterns and date format it uses; the mechanics of running a pattern, pulling capture group 1,
/// stripping thousands separators, and parsing a fixed-decimal amount are identical. Keeping them
/// here means the per-bank files stay small and contain only the bank-specific patterns — which is
/// exactly the part a maintainer re-tunes when real redacted samples land (v0.0.3-alpha).
///
/// All helpers are pure and offline: no state, no network, no AI. A non-match returns `nil`
/// (not an error) so a template can simply decline a message that is not its shape.
enum TemplateRegex {

    // MARK: - Compiled-regex cache (PERF-01)

    /// Compiled `NSRegularExpression`s are memoized by (pattern, caseSensitive) so the expensive ICU
    /// compilation happens once per literal pattern instead of on every helper call. Patterns are
    /// string literals across the 6 templates + heuristic, so the built-in set is bounded and warms
    /// after the first message. User-authored patterns (`RegexSandbox`, `CustomRegexEditorView`, learned
    /// `CustomTemplate`s) also flow through here, so the cache is now LRU-bounded (PE-039) to keep a
    /// process-life ceiling. The lock is an `os_unfair_lock` (PE-038): cheap to take, and the hot path is
    /// a double-checked read so a warm key returns under one short critical section instead of contending
    /// the heavier `NSLock` every fetch. Expect a 5–20x reduction in per-message parse CPU on the
    /// sender-less path.
    private static let regexCache = LRURegexCache(limit: 256)

    /// Compile-or-fetch a cached `NSRegularExpression` for `pattern`. Returns `nil` only for a
    /// genuinely malformed pattern (same failure mode as the old per-call `try?`).
    ///
    /// PE-038: a warm key is served by a double-checked read under `os_unfair_lock` (no ICU work inside
    /// the lock). On a miss the (expensive) compile happens *outside* the lock, then a second short
    /// critical section inserts it — so two threads racing the same cold pattern each compile once but
    /// never hold the lock across the compile, and a concurrent warm fetch is not blocked behind it.
    static func compiled(_ pattern: String, caseSensitive: Bool) -> NSRegularExpression? {
        let key = (caseSensitive ? "s:" : "i:") + pattern
        if let cached = regexCache.value(forKey: key) { return cached }
        let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        // PE-039: built-in template/heuristic literals are pinned (never evicted); only user-authored
        // patterns are eligible for LRU eviction once the cache is full.
        return regexCache.insert(regex, forKey: key, pinned: isBuiltInPattern(pattern))
    }

    /// PE-039: a pattern is "built-in" when it is one of the string literals baked into the templates /
    /// heuristic — i.e. it is registered in `builtInPatternKeys`, the snapshot the bundled templates
    /// warm on first use (see `registerBuiltInPattern`). Everything else (sandbox, custom editor, learned
    /// templates) is user-authored and stays LRU-evictable so user input can't pin the cache open forever.
    private static func isBuiltInPattern(_ pattern: String) -> Bool {
        builtInPatternsLock.withLock { builtInPatternKeys.contains(pattern) }
    }

    /// The set of raw pattern strings the bundled templates/heuristic compile. Populated lazily the first
    /// time each built-in pattern is seen via `registerBuiltInPattern` (templates opt in), so the pin is
    /// data-driven rather than a brittle "first N keys are built-in" heuristic.
    nonisolated(unsafe) private static var builtInPatternKeys: Set<String> = []
    private static let builtInPatternsLock = UnfairLock()

    /// Mark `pattern` as a built-in (pinned) literal. Bundled templates may call this for the patterns
    /// they own so those entries are never LRU-evicted. Idempotent and cheap; safe to call from any
    /// thread. No-op-equivalent for callers that don't opt in — such patterns simply stay evictable.
    static func registerBuiltInPattern(_ pattern: String) {
        builtInPatternsLock.withLock { _ = builtInPatternKeys.insert(pattern) }
    }

    /// PERF-122: the full-string `NSRange` over a normalized string, computed once so a template that
    /// runs many patterns over the same text can pass it to the `range:` helper overloads below instead
    /// of each call re-walking the string's UTF-16 view to rebuild the range. Pair with `normalize`d
    /// text held by the caller.
    static func fullRange(of normalized: String) -> NSRange {
        NSRange(normalized.startIndex..., in: normalized)
    }

    /// First capture group (group 1) of the first match, trimmed; `nil` if the pattern does not
    /// match or has no group 1. Matching is case-insensitive.
    ///
    /// The text is `normalize`d first, so every field a template extracts — amount, date, account,
    /// merchant, keyword — is matched against the ASCII-folded form. That single choke point is what
    /// makes the whole template set tolerant of Arabic-Indic digits, `ر.ع`, RTL marks and NBSP
    /// without any per-template code. The captured substring is returned from the normalized text;
    /// the original raw message is still what templates store on `ParseResult.rawMessage`.
    ///
    /// Pass `alreadyNormalized: true` when the caller already holds a `normalize`d string (PERF-09) so
    /// the message is not re-folded on every helper call — `normalize` is idempotent, so the result is
    /// identical, only cheaper.
    static func firstGroup(in text: String, pattern: String, caseSensitive: Bool = false,
                           alreadyNormalized: Bool = false) -> String? {
        guard let regex = compiled(pattern, caseSensitive: caseSensitive) else {
            return nil
        }
        let normalized = alreadyNormalized ? text : normalize(text)
        let full = NSRange(normalized.startIndex..., in: normalized)
        guard let match = regex.firstMatch(in: normalized, range: full),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: normalized) else {
            return nil
        }
        return String(normalized[range]).trimmingCharacters(in: .whitespaces)
    }

    /// P-04: a **wall-clock-bounded** group-1 match, using `enumerateMatches(options: .reportProgress)`
    /// instead of `firstMatch(in:range:)` so a pathological pattern can be interrupted mid-scan rather
    /// than running to completion (or hanging) — `firstMatch` cannot be interrupted once started. Used
    /// only for **user-authored** patterns that slipped past `CustomTemplate.looksCatastrophic` (the
    /// sandbox/custom-template path); every built-in template keeps using the ordinary, uninterruptible
    /// (but never pathological) `firstGroup`. Returns `nil` on no match, on timeout, or on a malformed
    /// pattern — a caller can't distinguish timeout from "no match", the same conservative fallback a
    /// non-match already gives.
    static func firstGroupBounded(in text: String, pattern: String, deadline: Date,
                                  alreadyNormalized: Bool = false) -> String? {
        guard let regex = compiled(pattern, caseSensitive: false) else { return nil }
        let normalized = alreadyNormalized ? text : normalize(text)
        let full = NSRange(normalized.startIndex..., in: normalized)
        var found: String?
        regex.enumerateMatches(in: normalized, options: [.reportProgress], range: full) { match, _, stop in
            if Date() >= deadline {
                stop.pointee = true
                return
            }
            guard let match, match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: normalized) else { return }
            found = String(normalized[range]).trimmingCharacters(in: .whitespaces)
            stop.pointee = true   // first match only, mirrors `firstGroup`'s `firstMatch` semantics
        }
        return found
    }

    /// PERF-122: `firstGroup` over already-normalized text with a precomputed full `NSRange` — for a
    /// template running several patterns over one message. `normalized`/`range` must correspond (use
    /// `fullRange(of:)`). Behaviour is identical to `firstGroup(in:pattern:alreadyNormalized:true)`.
    static func firstGroup(in normalized: String, range: NSRange, pattern: String,
                           caseSensitive: Bool = false) -> String? {
        guard let regex = compiled(pattern, caseSensitive: caseSensitive) else { return nil }
        guard let match = regex.firstMatch(in: normalized, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: normalized) else { return nil }
        return String(normalized[r]).trimmingCharacters(in: .whitespaces)
    }

    /// True when `pattern` matches anywhere in the (normalized) text. For presence checks that gate a
    /// branch but capture no value — unlike `firstGroup`, which needs a capture group and returns nil
    /// without one.
    static func contains(_ text: String, pattern: String, alreadyNormalized: Bool = false) -> Bool {
        guard let regex = compiled(pattern, caseSensitive: false) else {
            return false
        }
        let normalized = alreadyNormalized ? text : normalize(text)
        let full = NSRange(normalized.startIndex..., in: normalized)
        return regex.firstMatch(in: normalized, range: full) != nil
    }

    /// Parse a money amount captured by group 1 of `pattern` into `currency`.
    ///
    /// Thousands separators (commas) are stripped before parsing; the fractional precision is
    /// validated by `Money(decimalString:currency:)` against the currency scale (OMR = 3), so an
    /// amount with the wrong number of decimals is rejected rather than silently rounded.
    ///
    /// SEC-339: a comma is treated as *grouping* only when it forms well-formed thousands grouping
    /// (`1,234`, `12,345,678`). An **ambiguous** comma — `1,50` (locale decimal comma), `1,2345`
    /// (mis-grouped) — is rejected (`nil`) rather than silently stripped into a 100×-wrong value.
    /// Overflow of an oversized amount is already rejected by `Money.parse` (it reports overflow,
    /// which the `try?` maps to `nil`), so no separate overflow guard is needed here.
    static func money(in text: String, pattern: String, currency: Currency,
                      alreadyNormalized: Bool = false) -> Money? {
        guard let raw = firstGroup(in: text, pattern: pattern, alreadyNormalized: alreadyNormalized),
              commaGroupingIsUnambiguous(raw) else { return nil }
        let normalized = raw.replacingOccurrences(of: ",", with: "")
        return try? Money(decimalString: normalized, currency: currency)
    }

    /// ACC-13: like `money(in:pattern:currency:)` but also reports whether the captured amount carried a
    /// **partial** fraction that `Money` right-padded to the currency scale (`OMR 25.5` → 25.500). A
    /// caller can then route the amount to review rather than silently trusting a possibly-truncated
    /// value. `fractionWasPadded` is `false` when there is no match. Returns `nil` (no match / unparsable)
    /// exactly as `money(in:pattern:currency:)` does. Distinct name (not a return-type overload) so
    /// existing `money(...)` call sites stay unambiguous.
    static func moneyReportingPadding(in text: String, pattern: String, currency: Currency,
                                      alreadyNormalized: Bool = false)
        -> (money: Money, fractionWasPadded: Bool)? {
        // SEC-339: reject an ambiguous comma (locale decimal / mis-grouping) rather than strip it —
        // see `money(in:pattern:currency:)`.
        guard let raw = firstGroup(in: text, pattern: pattern, alreadyNormalized: alreadyNormalized),
              commaGroupingIsUnambiguous(raw) else { return nil }
        let cleaned = raw.replacingOccurrences(of: ",", with: "")
        guard let money = try? Money(decimalString: cleaned, currency: currency) else { return nil }
        return (money, hasPartialFraction(cleaned, currency: currency))
    }

    /// MA-06: fallback-chain sibling of `moneyReportingPadding(in:pattern:currency:)` — tries each of
    /// `patterns` in order (mirrors `money(in:patterns:currency:)`) and reports padding for whichever
    /// pattern first produces a match. Lets a template that needs a multi-pattern amount chain (e.g. a
    /// "credited" wording and a separate "reversed" wording) still get the ACC-13 padding signal instead
    /// of dropping to the plain, non-reporting `money(in:patterns:...)`.
    static func moneyReportingPadding(in text: String, patterns: [String], currency: Currency,
                                      alreadyNormalized: Bool = false)
        -> (money: Money, fractionWasPadded: Bool)? {
        let normalized = alreadyNormalized ? text : normalize(text)
        for pattern in patterns {
            if let result = moneyReportingPadding(in: normalized, pattern: pattern, currency: currency,
                                                  alreadyNormalized: true) {
                return result
            }
        }
        return nil
    }

    /// SEC-339: `true` when a captured amount's commas are unambiguous **thousands grouping**, so
    /// stripping them can't change the value's magnitude. A comma is grouping only when the integer
    /// part (everything before an optional `.` fraction) is `\d{1,3}(,\d{3})+` — e.g. `1,234`,
    /// `12,345,678`. A comma that does *not* fit that shape is ambiguous:
    ///   • `1,50` / `12,3`  — could be a locale decimal comma (`1.50`) worth 100× less than `150`;
    ///   • `1,2345` / `1,23` — mis-grouped digits we can't safely reinterpret.
    /// Such values are rejected by the caller (`nil` → next pattern/template → review) instead of
    /// being silently coerced. A comma-free amount always returns `true` (fast path). The check is on
    /// the raw ASCII capture; `amountBody` only ever emits ASCII digits, `,` and `.`.
    ///
    /// MA-05: exposed (not `private`) so every call site that strips a comma with a blind
    /// `replacingOccurrences(of: ",", with: "")` — outside this file's own `money`/`moneyReportingPadding`
    /// funnel — can gate that strip on the same guard instead of re-implementing (or omitting) it.
    static func commaGroupingIsUnambiguous(_ raw: String) -> Bool {
        guard raw.contains(",") else { return true }
        // Validate only the integer part; a trailing `.` fraction (already scale-checked by `Money`)
        // is not expected to carry commas, and `amountBody` never captures one after the dot.
        let intPart = raw.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? raw
        return TemplateRegex.contains(intPart, pattern: #"^\d{1,3}(?:,\d{3})+$"#, alreadyNormalized: true)
    }

    // MARK: - Per-field fallback chains (roadmap #10)

    /// First group-1 hit across `patterns`, tried in order. A template lists strict→relaxed variants so
    /// one wording change (a label tweak, an extra word) doesn't nil an otherwise-perfect parse, while
    /// each individual pattern stays precise and anchored. Returns `nil` only when none match.
    static func firstGroup(in text: String, patterns: [String], caseSensitive: Bool = false,
                           alreadyNormalized: Bool = false) -> String? {
        // PERF-06: normalize **once** for the whole chain, then run every relaxed variant against the
        // already-normalized text — `normalize` is idempotent, so the captures are identical, just no
        // longer re-folded 2–4× for one field.
        let normalized = alreadyNormalized ? text : normalize(text)
        for pattern in patterns {
            if let hit = firstGroup(in: normalized, pattern: pattern, caseSensitive: caseSensitive,
                                    alreadyNormalized: true) {
                return hit
            }
        }
        return nil
    }

    /// Money parsed from the first of `patterns` whose group 1 is a valid amount for `currency`.
    static func money(in text: String, patterns: [String], currency: Currency,
                      alreadyNormalized: Bool = false) -> Money? {
        // PERF-06: normalize once for the whole chain (see `firstGroup(in:patterns:)`).
        let normalized = alreadyNormalized ? text : normalize(text)
        for pattern in patterns {
            if let money = money(in: normalized, pattern: pattern, currency: currency,
                                 alreadyNormalized: true) {
                return money
            }
        }
        return nil
    }

    /// Date parsed from the first of `patterns` whose group 1 parses against `formats`.
    static func date(in text: String, patterns: [String], formats: [String],
                     timeZone: String = "Asia/Muscat") -> Date? {
        for pattern in patterns {
            if let date = date(in: text, pattern: pattern, formats: formats, timeZone: timeZone) {
                return date
            }
        }
        return nil
    }

    /// Last four digits of a masked account or card token, e.g. "XXXX8306" → "8306",
    /// "001 ###### 00410" → "0410". `nil` when the token is nil or holds no digits.
    static func lastFourDigits(_ token: String?) -> String? {
        guard let token else { return nil }
        // PERF-11/PERF-118: reverse-scan the ≤4 trailing digits instead of allocating a full filtered
        // String and then `.suffix(4)`. Identical result — the last up-to-four ASCII digits, in order.
        var collected: [Character] = []
        collected.reserveCapacity(4)
        for ch in token.reversed() where ch.isNumber {
            collected.append(ch)
            if collected.count == 4 { break }
        }
        return collected.isEmpty ? nil : String(collected.reversed())
    }

    /// Collapse runs of whitespace — including newlines and tabs — to single spaces, for multi-line
    /// **email** bodies so anchored label patterns (`Amount : …`, `Date/Time : …`) span line breaks.
    /// Applied only by the email extractors; deliberately **not** part of `normalize`, which preserves
    /// newlines so the SMS path's single-line captures stay bounded (v0.13.8).
    static func collapseWhitespace(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// PERF-120: `normalize` **and** collapse whitespace in one scalar pass, for the email extractors
    /// that today call `collapseWhitespace(normalize(...))` (two full-string rebuilds). Folds the same
    /// cosmetic scalars `normalize` does, then collapses any run of whitespace (incl. the spaces
    /// `normalize` just produced from NBSP/figure spaces) to a single space and trims the ends — so the
    /// result is identical to the two-call form, with one allocation. Templates opt in on the email path.
    static func normalizeCollapsingWhitespace(_ text: String) -> String {
        let normalized = normalize(text)
        return normalized.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Trailing-noise stripping (footer / URL)

    /// Strip a trailing promo / app-download footer and bare URLs that real bank SMS append after the
    /// transaction body — e.g. Bank Nizwa's `حمل التطبيق الأن : https://www.banknizwa.om/mb`. Removing it
    /// before field extraction stops a `merchant`/`counterparty` capture from swallowing the footer text
    /// or a URL. Applied explicitly by the templates/heuristic that need it; deliberately **not** part of
    /// the idempotent `normalize` (it changes content, not just folds cosmetics).
    static func stripTrailingNoise(_ text: String) -> String {
        // PERF-15: most bank SMS carry no footer/URL. A cheap substring check for the only two things
        // this strips — a bare URL, or an app-download/promo trailer keyword — skips both regex passes
        // entirely on the common case. The check covers every alternative the patterns below match.
        let hasURL = text.contains("http")
        let hasTrailer = text.contains("حمل التطبيق") || text.contains("حمّل التطبيق")
            || text.contains("للتحميل")
            || text.range(of: #"(?i)(?:download the app|get the app)"#, options: .regularExpression) != nil
        guard hasURL || hasTrailer else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var out = text
        // Drop an app-download / promo trailer and everything after it (dotall + case-insensitive).
        out = out.replacingOccurrences(
            of: #"(?is)\s*(?:حمل التطبيق|حمّل التطبيق|للتحميل|download the app|get the app).*$"#,
            with: "", options: .regularExpression)
        // Drop any remaining bare URL.
        out = out.replacingOccurrences(of: #"(?i)\bhttps?://\S+"#, with: " ", options: .regularExpression)
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Parse a date captured by group 1 of `pattern` using `format`.
    ///
    /// Uses `en_US_POSIX` (fixed, locale-independent parsing) and defaults to the Oman time zone,
    /// since launch banks send local Muscat timestamps.
    static func date(
        in text: String,
        pattern: String,
        format: String,
        timeZone: String = "Asia/Muscat"
    ) -> Date? {
        guard let raw = firstGroup(in: text, pattern: pattern) else { return nil }
        return formatter(format: format, timeZone: timeZone, fillReference: false).date(from: raw)
    }

    /// Parse a date captured by group 1 of `pattern`, trying each of `formats` in order and returning
    /// the first that parses. Real bank SMS drift across separators, 12/24-hour, seconds, and
    /// month-name vs numeric dates; one rigid format silently nils an otherwise-perfect parse (and
    /// since the date is a *required* field, that sinks the whole transaction). When a format omits a
    /// component the message itself omits — e.g. a year-less `19-JUN` alert — the missing part is
    /// filled from the current date, so the transaction lands in the right (recent) year rather than
    /// year 2000. Lenient parsing also absorbs month-case differences (`JUN` vs `Jun`).
    static func date(
        in text: String,
        pattern: String,
        formats: [String],
        timeZone: String = "Asia/Muscat"
    ) -> Date? {
        guard let raw = firstGroup(in: text, pattern: pattern) else { return nil }
        return parseDate(raw, formats: formats, timeZone: timeZone)
    }

    /// Parse an already-extracted date string against `formats` (no regex). Used when a template must
    /// assemble the date from more than one capture (e.g. a day-month and a time captured separately).
    ///
    /// **Deterministic.** Parsing is strict (`isLenient = false`) so an out-of-range field — a rolled
    /// "31 Feb" or a 13th month from a mis-captured token — is *rejected* (→ nil → review) rather than
    /// silently rolled into a plausible-but-wrong date. Components a format omits (e.g. seconds in
    /// `HH:mm`, or the whole time in a date-only format) are filled from a **fixed** reference, never
    /// the live wall clock — so the same SMS always yields the same timestamp. A format that supplies a
    /// component overrides the reference for it.
    /// PERF-121: pass `alreadyNormalized: true` when the token came from `firstGroup`/`groups` over
    /// already-normalized text (the common case — every template assembles the date from normalized
    /// captures), so it is not re-normalized per call. The whitespace collapse is a single manual scalar
    /// pass instead of an `NSRegularExpression` per attempt; result is identical to the old regex form.
    static func parseDate(
        _ raw: String,
        formats: [String],
        timeZone: String = "Asia/Muscat",
        alreadyNormalized: Bool = false
    ) -> Date? {
        let cleaned = collapseSpacesManually(alreadyNormalized ? raw : normalize(raw))
        for format in formats {
            guard let date = formatter(format: format, timeZone: timeZone).date(from: cleaned) else { continue }
            // PARSE-04: a format that omits the year fills it from the fixed year-2000 reference, dating
            // the transaction 26 years in the past. Re-anchor a year-less parse to the live Muscat year
            // (nearest of {current-1, current, current+1} to `now`), mirroring Bank Nizwa's guard, so a
            // generic year-less caller lands in the right recent year rather than 2000.
            if !formatHasYear(format) {
                return reanchorYear(date, timeZone: timeZone) ?? date
            }
            return date
        }
        return nil
    }

    /// True if `format` contains a year field token (`y`/`Y`/`u`) outside a quoted literal, so the parsed
    /// date's year comes from the input rather than the fixed component-fill reference (PARSE-04).
    private static func formatHasYear(_ format: String) -> Bool {
        var inLiteral = false
        for ch in format {
            if ch == "'" { inLiteral.toggle(); continue }
            if !inLiteral, ch == "y" || ch == "Y" || ch == "u" { return true }
        }
        return false
    }

    /// Re-anchor a year-less parse (whose year came from the fixed year-2000 reference) to the live year,
    /// choosing whichever of {current-1, current, current+1} places the timestamp nearest to `now`
    /// (PARSE-04, same closest-to-now guard as `BankNizwaTemplate.parseYearlessDate`). Returns `nil` if
    /// the calendar math fails, so the caller keeps the year-2000 date rather than dropping the parse.
    private static func reanchorYear(_ date: Date, timeZone: String, now: Date = Date()) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZone) ?? .gmt
        // Decompose the year-2000 parse and rebuild it per candidate year, preserving every other
        // component (month/day/time) exactly — avoids `date(bySetting:)`'s "next matching date" search.
        var components = calendar.dateComponents(
            [.month, .day, .hour, .minute, .second], from: date)
        let currentYear = calendar.component(.year, from: now)
        var best: Date?
        var bestDistance = TimeInterval.greatestFiniteMagnitude
        for year in [currentYear - 1, currentYear, currentYear + 1] {
            components.year = year
            guard let candidate = calendar.date(from: components) else { continue }
            let distance = abs(candidate.timeIntervalSince(now))
            if distance < bestDistance {
                bestDistance = distance
                best = candidate
            }
        }
        return best
    }

    /// Collapse every run of Unicode whitespace to a single space and trim the ends, in one pass — the
    /// `#"\s+"#`-regex replacement without compiling/running a regex (PERF-121). Equivalent for our date
    /// tokens, whose only whitespace is spaces `normalize` already produced.
    private static func collapseSpacesManually(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var lastWasSpace = false
        for ch in text {
            if ch.isWhitespace {
                if !lastWasSpace, !out.isEmpty { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        if out.last == " " { out.removeLast() }
        return out
    }

    // MARK: - Cached DateFormatters (PERF-12)

    /// `DateFormatter` construction (locale/calendar/ICU setup) is expensive and a multi-format date
    /// parse can build ~10 per call; across all templates on the sender-less path that is dozens of
    /// allocations per message. Memoize one formatter per (format, timeZone) — they are stateless
    /// for our fixed POSIX/strict config.
    ///
    /// PE-038: guarded by `os_unfair_lock` with a double-checked warm read (no `DateFormatter` build
    /// inside the lock), so concurrent date parses on the background ingest + foreground paths don't
    /// serialize on a heavyweight `NSLock`. PE-039: LRU-bounded so user-authored custom-template date
    /// formats (which feed arbitrary (format, timeZone) keys) can't grow the cache without bound. The
    /// few bundled template/heuristic formats warm first and stay hot under any sane bound.
    private static let formatterCache = LRUFormatterCache(limit: 64)

    /// Cached formatter for a (format, timeZone). `fillReference` mirrors the strict multi-format path's
    /// fixed component-fill reference; the single-format overload omits it to preserve its prior
    /// behaviour exactly.
    static func formatter(format: String, timeZone: String, fillReference: Bool = true) -> DateFormatter {
        let key = "\(fillReference ? "r" : "_")|\(timeZone)|\(format)"
        if let cached = formatterCache.value(forKey: key) { return cached }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: timeZone)
        formatter.isLenient = false
        if fillReference { formatter.defaultDate = componentFillReference }
        formatter.dateFormat = format
        return formatterCache.insert(formatter, forKey: key)
    }

    /// Fixed midnight reference whose components fill any the format omits, deterministically.
    /// (Year-less formats are handled explicitly by the template that needs them — see Bank Nizwa —
    /// so this reference's year is never relied on.)
    private static let componentFillReference: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        return calendar.date(from: DateComponents(year: 2000, month: 1, day: 1, hour: 0, minute: 0, second: 0))
            ?? Date(timeIntervalSinceReferenceDate: 0)
    }()

    /// Every full match of `pattern` in the (normalized) text, in order, each trimmed. Used by the
    /// heuristic parser to pick, e.g., the *first* and *last* decimal number in a message.
    static func allMatches(in text: String, pattern: String, caseSensitive: Bool = false,
                           alreadyNormalized: Bool = false) -> [String] {
        guard let regex = compiled(pattern, caseSensitive: caseSensitive) else {
            return []
        }
        let normalized = alreadyNormalized ? text : normalize(text)
        let full = NSRange(normalized.startIndex..., in: normalized)
        return regex.matches(in: normalized, range: full).compactMap { match in
            Range(match.range, in: normalized).map { String(normalized[$0]).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// PERF-122: `allMatches` over already-normalized text with a precomputed full `NSRange`. Identical
    /// to `allMatches(in:pattern:alreadyNormalized:true)`; saves the per-call UTF-16 range rebuild.
    static func allMatches(in normalized: String, range: NSRange, pattern: String,
                           caseSensitive: Bool = false) -> [String] {
        guard let regex = compiled(pattern, caseSensitive: caseSensitive) else { return [] }
        return regex.matches(in: normalized, range: range).compactMap { match in
            Range(match.range, in: normalized).map { String(normalized[$0]).trimmingCharacters(in: .whitespaces) }
        }
    }

    /// All capture groups (1…n) of the first match, each normalized + trimmed, or `nil` if the pattern
    /// does not match. For templates that must read several pieces from one anchored match (e.g. a
    /// day-month and a time together) so a later piece can't be hijacked by an unrelated earlier token.
    static func groups(in text: String, pattern: String, alreadyNormalized: Bool = false) -> [String]? {
        guard let regex = compiled(pattern, caseSensitive: false) else {
            return nil
        }
        let normalized = alreadyNormalized ? text : normalize(text)
        let full = NSRange(normalized.startIndex..., in: normalized)
        guard let match = regex.firstMatch(in: normalized, range: full), match.numberOfRanges > 1 else {
            return nil
        }
        var out: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: normalized) else { return nil }
            out.append(String(normalized[range]).trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    /// PERF-122: `groups` over already-normalized text with a precomputed full `NSRange`. Identical to
    /// `groups(in:pattern:alreadyNormalized:true)`; saves the per-call UTF-16 range rebuild.
    static func groups(in normalized: String, range: NSRange, pattern: String) -> [String]? {
        guard let regex = compiled(pattern, caseSensitive: false) else { return nil }
        guard let match = regex.firstMatch(in: normalized, range: range), match.numberOfRanges > 1 else {
            return nil
        }
        var out: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let r = Range(match.range(at: index), in: normalized) else { return nil }
            out.append(String(normalized[r]).trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    // MARK: - Shared fragments for real-format patterns (v0.0.3)

    /// The Omani rial as the launch banks actually write it in SMS: the ISO code, the common Latin
    /// abbreviations, and the Arabic "ر.ع". Compose into amount/balance patterns so a `ر.ع` or `RO`
    /// message is not rejected just for not spelling "OMR". Non-capturing, so group 1 stays the amount.
    static let omr = #"(?:OMR|RO\.?|R\.?O\.?|ر\.?ع\.?)"#

    /// The numeric body of a money amount — optional thousands separators, 0+ decimals. Looser than
    /// the old fixed `\.\d{3}` so whole-rial and 2-decimal amounts parse; `Money(decimalString:)` pads
    /// short fractions to the currency scale and rejects a fraction **longer** than the scale, so
    /// nothing is silently rounded.
    ///
    /// MA-01: the fraction was previously capped at `\.\d{1,3}`, so an over-precision amount like
    /// "12.3456" only captured "12.345" — a plausible-but-wrong value that slipped past `Money`'s own
    /// >3-decimal rejection because `Money` never saw the truncated 4th digit. The fraction is now
    /// unbounded (`\.\d+`) so the **whole** fraction is captured and `Money(decimalString:)` itself
    /// rejects the over-precision amount (→ `nil` → review/next tier) instead of the regex silently
    /// truncating it. Captures group 1.
    static let amountBody = #"([\d,]+(?:\.\d+)?)"#

    // MARK: - Shared currency detection (ACC-05 / ACC-11)

    /// Share the model's scale registry across the detector and every amount anchor. Bound ISO
    /// codes by letters rather than word boundaries so both JPY12750 and 12750JPY work, but
    /// a merchant such as JPYSHOP cannot supply the currency. Keep all fragments non-capturing.
    static let foreignISO: String = {
        let codes = Currency.knownScales.keys.filter { $0 != "OMR" }.sorted().joined(separator: "|")
        return #"(?<![\p{L}_])(?:\#(codes))(?![\p{L}_])"#
    }()
    static let currencyToken = #"(?:\#(omr)|\#(foreignISO))"#
    static let currencyOrSymbol = #"(?:\#(currencyToken)|\$|€|£)"#

    /// Detect the message's currency from an ISO code (word-bounded, so `SARAH` ≠ `SAR`), a symbol
    /// (€ £ $), or an Arabic currency mark. Defaults to OMR — the launch market — which also covers an
    /// explicit `OMR`/`ر.ع`/`RO`. The scale comes from `Currency`'s table, so a 2-decimal currency is
    /// never parsed with OMR's 3-decimal scale.
    ///
    /// Shared so the **authoritative** bank templates (ACC-11), the heuristic, and the AI fallback
    /// (ACC-05) all agree instead of each hardcoding OMR. Pass the already-normalized text when held.
    static func detectCurrency(in text: String, alreadyNormalized: Bool = false) -> Currency {
        let t = alreadyNormalized ? text : normalize(text)
        // bug-50: a currency marker only flips the message currency when it is **adjacent to an amount**
        // (immediately before or after a run of digits, allowing whitespace). A bare "$"/"GBP" in
        // a merchant name or promo line must not relabel the whole transaction. The ISO code stays
        // letter-bounded (so `SARAH` ≠ `SAR`); each check requires a neighbouring number. Two single-group
        // patterns (code-before-amount, code-after-amount) keep group 1 unambiguously the ISO code.
        if let code = firstGroup(in: t, pattern: #"(\#(foreignISO))\s*\d"#, alreadyNormalized: true) {
            return Currency(code: code.uppercased())
        }
        if let code = firstGroup(in: t, pattern: #"\d\s*(\#(foreignISO))"#, alreadyNormalized: true) {
            return Currency(code: code.uppercased())
        }
        // PERF-105: short-circuit the common OMR case. The remaining checks only match a foreign symbol
        // (€ £ $) or an Arabic foreign-currency mark (each begins with د or ر). One scalar-set pass tells
        // us if *any* such marker could be present; when none is, skip the sequential regex scans and
        // return OMR (the launch market) directly. Precedence among the symbols is unchanged for the
        // rare message that does carry one.
        var mayHaveForeignMarker = false
        for scalar in t.unicodeScalars {
            switch scalar.value {
            case 0x0024, 0x00A3, 0x20AC,   // $  £  €
                 0x062F, 0x0631:           // د  ر  (lead scalar of the Arabic foreign-currency marks)
                mayHaveForeignMarker = true
            default:
                continue
            }
            if mayHaveForeignMarker { break }
        }
        guard mayHaveForeignMarker else { return .omr }
        // bug-50: symbols too must sit next to a number (`$25`, `25 £`) — a symbol embedded in merchant
        // text can't flip the currency. Arabic foreign marks stay whole-token adjacent to a digit.
        if amountAdjacent(#"€"#, in: t) { return Currency(code: "EUR") }
        if amountAdjacent(#"£"#, in: t) { return Currency(code: "GBP") }
        if amountAdjacent(#"\$"#, in: t) { return Currency(code: "USD") }
        if amountAdjacent(#"د\.إ"#, in: t) { return Currency(code: "AED") }
        if amountAdjacent(#"ر\.س"#, in: t) { return Currency(code: "SAR") }
        if amountAdjacent(#"د\.ك"#, in: t) { return Currency(code: "KWD") }
        if amountAdjacent(#"د\.ب"#, in: t) { return Currency(code: "BHD") }
        if amountAdjacent(#"ر\.ق"#, in: t) { return Currency(code: "QAR") }
        return .omr
    }

    /// bug-50: true when the (regex-escaped) currency `marker` sits immediately before or after a run of
    /// digits, allowing a single optional space (`$25`, `25 £`, `ر.س 5`). Keeps a bare symbol buried in a
    /// merchant name or promo line from relabelling the whole message's currency. `text` is already
    /// normalized by the caller.
    private static func amountAdjacent(_ marker: String, in text: String) -> Bool {
        contains(text, pattern: #"(?:\#(marker)\s{0,2}\d|\d\s{0,2}\#(marker))"#, alreadyNormalized: true)
    }

    /// True when a captured decimal `raw` carries a **partial** fraction for `currency` — a non-zero
    /// number of fractional digits that is fewer than the currency's scale (ACC-13). `Money` silently
    /// right-pads such a value (`OMR 25.50` → 25.500), so the caller should route the parse to review
    /// rather than trust a possibly-truncated amount. A whole-rial shape (no `.`) or a full-scale
    /// fraction returns `false`.
    static func hasPartialFraction(_ raw: String, currency: Currency) -> Bool {
        guard currency.minorUnitScale > 0,
              let dot = raw.firstIndex(of: ".") else { return false }
        let fracCount = raw.distance(from: raw.index(after: dot), to: raw.endIndex)
        return fracCount > 0 && fracCount < currency.minorUnitScale
    }

    // MARK: - Arabic affix-tolerant cue matching (docs/Plans/2026-07-27-layered-parser-spec.md §6.1)

    /// Build an Arabic keyword pattern with **affix tolerance**. ICU's `\b` does not segment Arabic on a
    /// prefixed particle (ال، و، ب، ل، ف، ك) glued directly onto the next word with no space — a naive
    /// `\bخصم\b` misses "الخصم"/"والخصم" while working fine in English, which would silently
    /// **under-match Arabic while English keeps working** — the worse of the two failure modes given
    /// Arabic is a launch gate:
    /// ```
    /// // WRONG — \b does not fire before ال in "الخصم"
    /// #"\bخصم\b"#
    /// // RIGHT
    /// #"(?<![\p{Arabic}])(?:ال|و|ب|ل|ف|ك)?خصم(?![\p{Arabic}])"#
    /// ```
    /// Every Arabic cue should route through this one helper so the tolerance rule lives in exactly one
    /// place, rather than each call site hand-rolling its own `(?:ال)?`-style prefix (as the pre-layered
    /// parser's cue lists on `HeuristicParser` still do — those stay untouched; see
    /// `KeywordLayer`/`AnchoredLayer` for the callers of this helper).
    ///
    /// `stem` is bounded on both sides by "not another Arabic letter" — not ICU's `\b`, which does not
    /// fire at an Arabic/particle boundary — so the root can't be found glued inside an unrelated longer
    /// word in either direction. Deliberately conservative: a possessive/object suffix glued onto the
    /// root ("خصمك") still fails to match — only the prefix particles real bank wording actually uses are
    /// tolerated, not every way a root could be embedded in a longer word.
    static func arabicCue(_ stem: String) -> String {
        #"(?<![\p{Arabic}])(?:ال|و|ب|ل|ف|ك)?"# + stem + #"(?![\p{Arabic}])"#
    }

    /// Fold an Arabic string into a stable form for **keyword matching only** (v0.13.7) — never for
    /// stored/displayed text. Removes harakāt (short vowels ً ٌ ٍ َ ُ ِ ّ ْ, superscript alef, tatweel) and
    /// unifies the letter variants banks spell inconsistently (آ أ إ ٱ → ا · ى → ي · ة → ه), and lowercases
    /// Latin. So a vocalised or variant keyword ("خَصْم", "اسـترداد") matches its plain form. Applied at
    /// keyword-comparison sites (e.g. `HeuristicParser`, `MessageClassifier`), *not* in `normalize`, so a
    /// captured merchant name keeps its exact spelling.
    static func foldArabicForMatch(_ text: String) -> String {
        // PERF-10: plain-ASCII fast path. When the text has no Arabic/letter-variant scalar and no
        // uppercase Latin to lower, folding is the identity — skip the per-scalar rebuild entirely. (An
        // uppercase ASCII letter still needs `lowercased()`, so the guard also requires no A–Z.)
        if text.unicodeScalars.allSatisfy({ $0.value < 0x0080 && !($0.value >= 0x41 && $0.value <= 0x5A) }) {
            return text
        }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.lowercased().unicodeScalars {
            switch scalar.value {
            case 0x064B...0x065F, 0x0670, 0x0640:        // harakāt, superscript alef, tatweel — drop
                continue
            case 0x0622, 0x0623, 0x0625, 0x0671:         // آ أ إ ٱ → ا
                out.append(Unicode.Scalar(0x0627)!)
            case 0x0649:                                 // ى → ي
                out.append(Unicode.Scalar(0x064A)!)
            case 0x0629:                                 // ة → ه
                out.append(Unicode.Scalar(0x0647)!)
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    // MARK: - Position-preserving blanking + diacritic-tolerant matching (LP-6 coordinate-space fix)

    /// Replace every match of `pattern` with a run of spaces of the SAME UTF-16 length as the match —
    /// unlike `replacingOccurrences(with: " ")` (a single space regardless of match length), this
    /// preserves the length of `text`, so an offset captured from the blanked string is the SAME offset
    /// it would have been in `text` itself. `PositionalLayer`/`AnchoredLayer` need this: they track a
    /// field's UTF-16 offset across amount/account/institution/balance to enforce a relative-order
    /// constraint, and a length-changing blank (the old `dateBlanked`/balance-label blanking, which
    /// replaced a whole matched span with a single space) silently shifted every offset after the blanked
    /// span — comparing positions from that shrunk string against positions from an unblanked one compares
    /// incomparable coordinates. `blankMatches` makes a blanked derivative of a string index-identical to
    /// its source, so positions found in it are directly comparable to positions found in the source (or
    /// in any other same-source derivative built the same way).
    static func blankMatches(in text: String, pattern: String, caseInsensitive: Bool = false) -> String {
        guard let regex = compiled(pattern, caseSensitive: !caseInsensitive) else { return text }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var result = ""
        result.reserveCapacity(ns.length)
        var lastEnd = 0
        for match in regex.matches(in: text, range: full) {
            let range = match.range
            guard range.location >= lastEnd else { continue }   // defensive: ignore an overlapping match
            if range.location > lastEnd {
                result += ns.substring(with: NSRange(location: lastEnd, length: range.location - lastEnd))
            }
            result += String(repeating: " ", count: range.length)
            lastEnd = range.location + range.length
        }
        if lastEnd < ns.length {
            result += ns.substring(from: lastEnd)
        }
        return result
    }

    /// Build a regex pattern for an already-canonicalized `literal` (one already passed through
    /// `foldArabicForMatch`, so it carries no harakāt/tatweel/letter-variant spellings of its own) that
    /// matches against **un-folded canonical text** — tolerating interspersed harakāt/tatweel between
    /// letters and the same letter-variant equivalences `foldArabicForMatch` folds in the TEXT (آ/أ/إ/ٱ↔ا,
    /// ى↔ي, ة↔ه) — instead of folding the text itself. Folding the TEXT can DROP characters (harakāt/
    /// tatweel have no ASCII counterpart), which shifts every later UTF-16 offset relative to an unfolded
    /// coordinate space; folding the PATTERN instead means a match's offset lands directly in the
    /// untouched canonical string, so it stays comparable to every other locator's offset in that same
    /// string (the fix for `PositionalLayer`/`AnchoredLayer`'s institution-mention position, previously
    /// searched against `foldArabicForMatch`-folded text — a different, potentially shorter, coordinate
    /// space than the `dateBlanked`/`normalized` text every other field candidate was positioned in).
    /// Compile the result case-insensitively so a Latin literal ("bank muscat") still matches title case.
    static func diacriticTolerantPattern(_ literal: String) -> String {
        let harakat = #"[\u064B-\u065F\u0670\u0640]*"#
        let variants: [Character: String] = ["ا": "[اآأإٱ]", "ي": "[يى]", "ه": "[هة]"]
        let body = literal.map { ch -> String in
            if let cls = variants[ch] { return cls }
            if ch == " " { return #"\s+"# }
            return NSRegularExpression.escapedPattern(for: String(ch))
        }.joined(separator: harakat)
        return harakat + body + harakat
    }

    /// Fold the cosmetic variations real bank SMS carry into the plain ASCII the templates' patterns
    /// expect: Arabic-Indic (٠–٩) and Persian (۰–۹) digits → ASCII; Arabic decimal/thousands marks
    /// (٫ ٬) → `.`/`,`; non-breaking spaces → a normal space (so `\s` matches); bidi/zero-width control
    /// marks (LRM/RLM/isolates/BOM) dropped. Letters — Arabic or Latin — are untouched; only digits,
    /// separators, and invisible formatting marks change.
    ///
    /// **Idempotent** (PERF-09): every case maps a scalar to an ASCII scalar (or drops it) whose own
    /// normalized form is itself, so `normalize(normalize(x)) == normalize(x)`. That guarantee is what
    /// lets helpers accept `alreadyNormalized` text and skip re-folding — a caller that reasoned about
    /// positions in its normalized text gets the identical string back.
    static func normalize(_ text: String) -> String {
        // PERF-10 / PERF-23: no-op fast path. `normalize` only ever maps a *specific* set of non-ASCII
        // scalars (Arabic-Indic/Persian/full-width digits, Arabic/full-width separators, exotic spaces,
        // tatweel, bidi marks); every other scalar — including plain Arabic *letters* and all ASCII —
        // maps to itself. So a message that touches none of those (the common Latin SMS *and* an
        // Arabic-letter-only merchant line) is returned unchanged without allocating a new scalar view.
        // The scan is the same per-scalar cost as the rebuild loop, but avoids the allocation + `String`
        // rebuild when no fold is needed. Idempotency is preserved: a normalized string folds to itself.
        if text.unicodeScalars.allSatisfy({ !scalarNeedsNormalization($0.value) }) { return text }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0660...0x0669:                       // Arabic-Indic digits ٠..٩
                out.append(Unicode.Scalar(scalar.value - 0x0660 + 0x30)!)
            case 0x06F0...0x06F9:                       // Extended Arabic-Indic (Persian) ۰..۹
                out.append(Unicode.Scalar(scalar.value - 0x06F0 + 0x30)!)
            case 0xFF10...0xFF19:                       // Full-width digits ０..９ (some banks' stylised fonts)
                out.append(Unicode.Scalar(scalar.value - 0xFF10 + 0x30)!)
            case 0x066B:                                // Arabic decimal separator ٫
                out.append(".")
            case 0xFF0E:                                // Full-width full stop ．
                out.append(".")
            case 0x066C:                                // Arabic thousands separator ٬
                out.append(",")
            case 0xFF0C:                                // Full-width comma ，
                out.append(",")
            case 0x00A0, 0x2007, 0x2009, 0x202F, 0x3000: // (no-break / figure / thin / narrow / ideographic) spaces
                out.append(" ")
            case 0x0640:                                // Arabic tatweel/kashida ـ — cosmetic elongation
                break                                   // drop it so "خصــم" matches the keyword "خصم"
            case 0x200E, 0x200F, 0x061C,                // LRM / RLM / Arabic letter mark
                 0x202A...0x202E,                       // bidi embeddings & overrides
                 0x2066...0x2069,                       // bidi isolates
                 0xFEFF:                                 // zero-width no-break space / BOM
                break                                   // drop invisible formatting marks
            default:
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// PERF-23: the exact set of scalar values `normalize`'s switch maps to something other than itself
    /// (folded digits/separators/spaces, or a dropped tatweel/bidi mark). Kept in lock-step with that
    /// switch so the no-op fast path can skip the scalar-view rebuild whenever a message contains none of
    /// them. Every value not listed here — all ASCII and all Arabic *letters* — falls through `default`
    /// and is emitted unchanged, so returning the original string is equivalent to rebuilding it.
    @inline(__always)
    private static func scalarNeedsNormalization(_ value: UInt32) -> Bool {
        switch value {
        case 0x0660...0x0669,                       // Arabic-Indic digits ٠..٩
             0x06F0...0x06F9,                       // Extended Arabic-Indic (Persian) ۰..۹
             0xFF10...0xFF19,                       // Full-width digits ０..９
             0x066B, 0xFF0E,                        // Arabic / full-width decimal separators → .
             0x066C, 0xFF0C,                        // Arabic / full-width thousands separators → ,
             0x00A0, 0x2007, 0x2009, 0x202F, 0x3000, // exotic spaces → space
             0x0640,                                // tatweel — dropped
             0x200E, 0x200F, 0x061C,                // LRM / RLM / Arabic letter mark — dropped
             0x202A...0x202E,                       // bidi embeddings & overrides — dropped
             0x2066...0x2069,                       // bidi isolates — dropped
             0xFEFF:                                // ZWNBSP / BOM — dropped
            return true
        default:
            return false
        }
    }
}

// MARK: - Concurrency + bounded-cache primitives (PE-038 / PE-039)

/// PE-038: a thin, `Sendable` wrapper over `os_unfair_lock`. Cheaper to acquire than `NSLock` for the
/// short, uncontended critical sections the regex/formatter caches use (a dictionary lookup or insert),
/// which is exactly the access pattern the foreground paste/test-drive path and the background ingest
/// path share. `os_unfair_lock` is non-recursive and must not be held across a suspension point; both
/// caches only ever take it around synchronous dictionary work, so that contract holds.
final class UnfairLock: @unchecked Sendable {
    private let _lock: os_unfair_lock_t

    init() {
        _lock = .allocate(capacity: 1)
        _lock.initialize(to: os_unfair_lock())
    }

    deinit {
        _lock.deinitialize(count: 1)
        _lock.deallocate()
    }

    @inline(__always)
    func withLock<R>(_ body: () throws -> R) rethrows -> R {
        os_unfair_lock_lock(_lock)
        defer { os_unfair_lock_unlock(_lock) }
        return try body()
    }
}

/// PE-039: a small LRU-bounded cache for compiled `NSRegularExpression`s with a *pinned* set that is
/// never evicted (the bundled template/heuristic literals). User-authored patterns (sandbox, custom
/// editor, learned templates) are evictable, so an unbounded stream of distinct user patterns can no
/// longer retain an unbounded number of `NSRegularExpression`s for process life.
///
/// PE-038: reads and writes are serialized by a single `os_unfair_lock` taken only around the
/// dictionary work — the expensive ICU compile happens in the caller *outside* the lock, so a warm
/// lookup never waits behind a cold compile.
final class LRURegexCache: @unchecked Sendable {
    private let lock = UnfairLock()
    private let limit: Int
    private var storage: [String: NSRegularExpression] = [:]
    /// PERF-18: recency is tracked by a monotonic use-stamp per evictable key rather than an ordered
    /// array. A warm hit is an O(1) dictionary write (bump the stamp) instead of the old
    /// `firstIndex(of:)` + `remove(at:)` linear scan-and-shift under the lock; the O(n) work moves to the
    /// eviction path (finding the min stamp), which runs only when the evictable set actually overflows.
    private var useStamp: [String: UInt64] = [:]
    private var clock: UInt64 = 0
    private var pinnedKeys: Set<String> = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    /// Warm read with LRU touch. Returns `nil` on a miss so the caller compiles outside the lock.
    func value(forKey key: String) -> NSRegularExpression? {
        lock.withLock {
            guard let value = storage[key] else { return nil }
            if !pinnedKeys.contains(key) { touch(key) }
            return value
        }
    }

    /// Insert (or return the already-present value if another thread won the race). When `pinned`, the
    /// entry is exempt from eviction. Returns the value now resident for `key`.
    @discardableResult
    func insert(_ value: NSRegularExpression, forKey key: String, pinned: Bool) -> NSRegularExpression {
        lock.withLock {
            if let existing = storage[key] {
                if pinned { pin(key) }
                else if !pinnedKeys.contains(key) { touch(key) }
                return existing
            }
            storage[key] = value
            if pinned {
                pin(key)
            } else {
                touch(key)
                evictIfNeeded()
            }
            return value
        }
    }

    // MARK: lock-held helpers

    /// O(1) recency touch: stamp the key with the next tick of the monotonic clock.
    private func touch(_ key: String) {
        clock &+= 1
        useStamp[key] = clock
    }

    private func pin(_ key: String) {
        pinnedKeys.insert(key)
        useStamp.removeValue(forKey: key)
    }

    private func evictIfNeeded() {
        // Bound the count of *evictable* entries; pinned entries aren't stamped so they never count
        // against the limit — the bundled literals are always retained. Evict the least-recently-used
        // (smallest stamp) until back under the bound; the min scan runs only on overflow.
        while useStamp.count > limit,
              let oldest = useStamp.min(by: { $0.value < $1.value })?.key {
            useStamp.removeValue(forKey: oldest)
            storage.removeValue(forKey: oldest)
        }
    }
}

/// PE-039: LRU-bounded `DateFormatter` cache. Same lock/eviction discipline as `LRURegexCache`; there is
/// no pinned set because the bundled formats are few and naturally stay hot under the bound, while
/// user-authored custom-template date formats are the unbounded source this caps. The build of a
/// `DateFormatter` happens in the caller outside the lock (PE-038).
final class LRUFormatterCache: @unchecked Sendable {
    private let lock = UnfairLock()
    private let limit: Int
    private var storage: [String: DateFormatter] = [:]
    /// PERF-18: monotonic use-stamp recency (see `LRURegexCache`) — O(1) warm-hit touch, O(n) only on
    /// eviction, instead of the per-hit `firstIndex(of:)` + `remove(at:)` linear scan under the lock.
    private var useStamp: [String: UInt64] = [:]
    private var clock: UInt64 = 0

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func value(forKey key: String) -> DateFormatter? {
        lock.withLock {
            guard let value = storage[key] else { return nil }
            touch(key)
            return value
        }
    }

    @discardableResult
    func insert(_ value: DateFormatter, forKey key: String) -> DateFormatter {
        lock.withLock {
            if let existing = storage[key] {
                touch(key)
                return existing
            }
            storage[key] = value
            touch(key)
            while useStamp.count > limit,
                  let oldest = useStamp.min(by: { $0.value < $1.value })?.key {
                useStamp.removeValue(forKey: oldest)
                storage.removeValue(forKey: oldest)
            }
            return value
        }
    }

    /// O(1) recency touch: stamp the key with the next tick of the monotonic clock.
    private func touch(_ key: String) {
        clock &+= 1
        useStamp[key] = clock
    }
}
