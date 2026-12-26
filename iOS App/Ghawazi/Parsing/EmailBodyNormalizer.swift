// Deterministic on-device HTML→text + forwarded-email chrome stripper for the `ImportSource.email` path.
import Foundation

/// Turns a forwarded **bank email** (HTML body, quoted-reply chrome, forwarded headers) into the plain
/// transaction text the existing template/heuristic engine already parses for SMS (NF-022).
///
/// WHY THIS EXISTS. `email_router` (VPS) and `ImportSource.email` exist, but the client had **no path** to
/// strip HTML/quoted-reply chrome — so a forwarded bank *email* reached the templates as raw markup and
/// failed to match. This is the missing deterministic, **on-device** pre-step (offline-first — not the
/// server router): decode the HTML to text, drop the `On … wrote:` / `From: … Sent: …` forwarded headers
/// and `>`-quoted reply lines, collapse the wrapping, and hand the engine a clean body that parses *like an
/// SMS*. Distinct from FB1-10/14 (those are template/sender concerns, not body de-chroming).
///
/// PURE & OFFLINE. No network, no AI, no state — every helper is a deterministic string transform. A body
/// that is already plain SMS-shaped text passes through essentially unchanged (the HTML detector short-
/// circuits), so feeding SMS through this is safe and cheap. The output is intended to be handed straight to
/// `ParsingEngine` / `IngestionService`; it is **not** field extraction and never fabricates a transaction.
public enum EmailBodyNormalizer {

    // MARK: - Public entry

    /// The clean, engine-ready text for a forwarded email `body`. Pass the raw email text or HTML; receive a
    /// de-chromed plain-text body the existing templates/heuristic can parse like an SMS.
    ///
    /// Pipeline (each step is a no-op when not applicable, so the function is safe on plain SMS too):
    /// 1. decode HTML entities + strip tags **iff** the body looks like HTML (cheap detector first);
    /// 2. drop forwarded/quoted chrome (`From:`/`Sent:` header blocks, `On … wrote:` intros, `>` quotes,
    ///    signature `-- ` blocks, common footers);
    /// 3. collapse the email's hard-wrapping / blank-line runs into the single-line-ish shape SMS arrives in.
    ///
    /// Idempotent in spirit: running it on its own output yields the same text (the HTML detector is false on
    /// already-plain output, and the chrome/whitespace passes have nothing left to remove).
    public static func normalizedBody(_ body: String) -> String {
        var text = hardeningUnicode(body)
        if looksLikeHTML(text) {
            text = plainText(fromHTML: text)
        }
        text = strippingForwardedChrome(text)
        text = collapsingWrapping(text)
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Unicode hardening (SEC-337)

    /// Deterministic Unicode sanitation run FIRST, before any HTML/chrome/whitespace pass, so every later
    /// stage — and the downstream parser — sees a canonical, spoof-free string. Two concerns:
    ///
    /// 1. **Bidi & invisible controls.** Strip Unicode bidirectional overrides/isolates and zero-width /
    ///    soft-hyphen / BOM code points. A right-to-left override (U+202E) can visually reorder an amount or
    ///    merchant ("OMR 1.234" ⇄ "432.1 RMO"); zero-width joiners/spaces can be injected mid-field to defeat
    ///    a template match or to make the human-visible text differ from what the engine extracts. None of
    ///    these carry transaction meaning in a bank alert (Arabic shaping is handled by the renderer on the
    ///    raw letters, not by ZWJ/ZWNJ), so removing them is lossless for our text and closes the spoof gap.
    /// 2. **Canonical composition (NFC).** Fold decomposed sequences (e.g. a base letter + combining mark) to
    ///    their precomposed form so visually identical strings compare and parse identically — the templates
    ///    and heuristic match on precomposed code points.
    ///
    /// Pure, offline, idempotent: no network, no state; running it on its own output is a no-op.
    static func hardeningUnicode(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(text.unicodeScalars.count)
        for scalar in text.unicodeScalars where !isStrippableFormatScalar(scalar) {
            scalars.append(scalar)
        }
        return String(scalars).precomposedStringWithCanonicalMapping
    }

    /// True for bidi-control/override/isolate and zero-width / invisible formatting scalars that must never
    /// survive into parsed transaction text. Tab/newline/normal spaces are deliberately NOT included (kept
    /// for the chrome/wrapping passes). Conservative and exhaustive over the known spoofing code points.
    private static func isStrippableFormatScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x200B, 0x200C, 0x200D:            // ZWSP, ZWNJ, ZWJ
            return true
        case 0x200E, 0x200F:                    // LRM, RLM
            return true
        case 0x202A...0x202E:                   // LRE, RLE, PDF, LRO, RLO
            return true
        case 0x2060, 0x2061, 0x2062, 0x2063, 0x2064: // WORD JOINER + invisible math operators
            return true
        case 0x2066...0x2069:                   // LRI, RLI, FSI, PDI
            return true
        case 0x00AD:                            // SOFT HYPHEN
            return true
        case 0xFEFF:                            // BOM / ZERO WIDTH NO-BREAK SPACE
            return true
        default:
            return false
        }
    }

    /// `normalizedBody` only when the source is actually an email; otherwise the input is returned unchanged.
    /// Lets a caller route every intake through one call without special-casing SMS at the call site.
    ///
    /// ADDITIVE: `ImportSource` already defines `.email`; this reads it, it does not change it.
    public static func normalizedBody(_ body: String, source: ImportSource) -> String {
        source == .email ? normalizedBody(body) : body
    }

    // MARK: - HTML detection

    /// Cheap, allocation-free guess at whether `text` is HTML (so plain SMS skips the tag/entity passes).
    /// True when it carries a recognised block/inline tag or a `&entity;`. Deliberately conservative — a
    /// false negative just means the (still-correct) chrome pass runs on raw text; a false positive only
    /// triggers an entity/tag pass that is a no-op on tag-free text.
    static func looksLikeHTML(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("<html") || lowered.contains("<body") || lowered.contains("<table")
            || lowered.contains("<div") || lowered.contains("<span") || lowered.contains("<p>")
            || lowered.contains("<p ") || lowered.contains("<br") || lowered.contains("<td")
            || lowered.contains("</") {
            return true
        }
        // A bare `&nbsp;`/`&amp;`-style entity without tags still warrants the entity-decode pass.
        return text.contains("&") && text.range(of: #"&(#\d+|#x[0-9A-Fa-f]+|[A-Za-z]+);"#,
                                                 options: .regularExpression) != nil
    }

    // MARK: - HTML → text

    /// Deterministic HTML→text: drop `<script>`/`<style>` payloads, turn block boundaries into newlines,
    /// remove all remaining tags, then decode the handful of entities real bank emails carry. No parser, no
    /// network — a single ordered set of regex/string transforms so the result is stable and testable.
    // PERF-002: the seven HTML-stripping patterns are fixed strings — compile them ONCE as statics instead
    // of on every HTML email. `replacingOccurrences(options: .regularExpression)` recompiled each pattern
    // per call; these hoisted `NSRegularExpression`s are reused across every message.
    private static let scriptBlockRegex = try! NSRegularExpression(pattern: #"(?i)<\s*script(\s[^>]*)?>[\s\S]*?<\s*/\s*script\s*>"#)
    private static let styleBlockRegex  = try! NSRegularExpression(pattern: #"(?i)<\s*style(\s[^>]*)?>[\s\S]*?<\s*/\s*style\s*>"#)
    private static let headBlockRegex   = try! NSRegularExpression(pattern: #"(?i)<\s*head(\s[^>]*)?>[\s\S]*?<\s*/\s*head\s*>"#)
    private static let commentsRegex    = try! NSRegularExpression(pattern: #"<!--[\s\S]*?-->"#)
    private static let blockBreaksRegex = try! NSRegularExpression(pattern: #"(?i)<\s*br\s*/?\s*>|</\s*(p|div|tr|table|li|h[1-6]|blockquote)\s*>"#)
    private static let tableCellRegex   = try! NSRegularExpression(pattern: #"(?i)</\s*(td|th)\s*>"#)
    private static let tagStripRegex    = try! NSRegularExpression(pattern: #"<[^>]+>"#)

    /// Apply a precompiled regex, replacing every match with a LITERAL string (never a `$`-template).
    private static func replacingAll(_ regex: NSRegularExpression, in text: String, with literal: String) -> String {
        let ns = text as NSString
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: ns.length),
            withTemplate: NSRegularExpression.escapedTemplate(for: literal)
        )
    }

    static func plainText(fromHTML html: String) -> String {
        var s = html

        // 1. Remove script/style/head blocks entirely (their text content is never transaction data).
        s = replacingAll(scriptBlockRegex, in: s, with: " ")
        s = replacingAll(styleBlockRegex, in: s, with: " ")
        s = replacingAll(headBlockRegex, in: s, with: " ")

        // 2. Comments.
        s = replacingAll(commentsRegex, in: s, with: " ")

        // 3. Block-level boundaries → newline (so words on adjacent rows/cells don't fuse). `<br>` and the
        //    end of common block/cell/row tags each become a line break before tags are stripped.
        s = replacingAll(blockBreaksRegex, in: s, with: "\n")
        // Table cells → space, so "Amount</td><td>OMR 5.000" reads as "Amount OMR 5.000".
        s = replacingAll(tableCellRegex, in: s, with: " ")

        // 4. Strip every remaining tag.
        s = replacingAll(tagStripRegex, in: s, with: "")

        // 5. Decode entities (named + numeric) last, so an entity that decodes to '<' can't reopen a tag.
        s = decodingEntities(s)

        return s
    }

    /// Decode the small, fixed set of HTML entities forwarded bank emails actually contain — named ones
    /// plus decimal (`&#38;`) and hex (`&#x26;`) numeric refs. Unknown named entities are left verbatim
    /// (never a transaction field), so the transform stays lossless-where-it-matters and deterministic.
    static func decodingEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var s = text
        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&#160;", " "),
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&ldquo;", "“"), ("&rdquo;", "”"),
            ("&middot;", "·"), ("&bull;", "•"), ("&deg;", "°"), ("&trade;", "™"),
            ("&copy;", "©"), ("&reg;", "®"), ("&euro;", "€"), ("&pound;", "£"), ("&cent;", "¢"),
        ]
        for (entity, replacement) in named {
            if s.contains(entity) { s = s.replacingOccurrences(of: entity, with: replacement) }
        }
        s = decodingNumericEntities(s)
        return s
    }

    /// Decode `&#NN;` (decimal) and `&#xHH;` (hex) numeric character references to their scalar. Out-of-range
    /// or malformed refs are left as-is rather than dropped (deterministic, no data invention).
    /// PERF-001: the numeric-entity pattern is fixed — compile it once, not per message.
    private static let numericEntityRegex = try! NSRegularExpression(pattern: #"&#(x[0-9A-Fa-f]+|\d+);"#)

    private static func decodingNumericEntities(_ text: String) -> String {
        guard text.contains("&#") else { return text }
        let regex = numericEntityRegex
        let ns = text as NSString
        var result = ""
        var lastEnd = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: lastEnd, length: match.range.location - lastEnd))
            let token = ns.substring(with: match.range(at: 1))
            let value: UInt32?
            if token.hasPrefix("x") || token.hasPrefix("X") {
                value = UInt32(token.dropFirst(), radix: 16)
            } else {
                value = UInt32(token)
            }
            // PARSE-21: reject C0 controls (< 0x20, except tab/newline/CR) — a `&#0;`/`&#7;` would otherwise
            // decode to a NUL/BEL that lands inside a captured merchant/reference; leave the ref verbatim.
            if let v = value, v >= 0x20 || v == 0x09 || v == 0x0A || v == 0x0D,
               let scalar = Unicode.Scalar(v) {
                result.unicodeScalars.append(scalar)
            } else {
                result += ns.substring(with: match.range) // leave malformed/out-of-range/control ref verbatim
            }
            lastEnd = match.range.location + match.range.length
        }
        result += ns.substring(from: lastEnd)
        return result
    }

    // MARK: - Forwarded / quoted chrome

    /// Quoted-reply / forwarded-header intro lines (EN + AR), pre-lowered for a folded `contains` check.
    /// A line that *starts with* one of these is the boundary into reply chrome, or is itself a header.
    private static let chromeLinePrefixes: [String] = [
        "from:", "sent:", "to:", "cc:", "bcc:", "subject:", "date:", "reply-to:",
        "من:", "إلى:", "الى:", "التاريخ:", "الموضوع:", "بتاريخ",
    ]

    /// Markers that begin an attribution intro ("On <date>, <name> wrote:") whose *line* should be dropped.
    private static let attributionContains: [String] = [
        " wrote:", "wrote:", "كتب:", "----- forwarded message", "---------- forwarded message",
        "begin forwarded message", "original message", "رسالة أصلية", "رسالة معاد توجيهها",
    ]

    /// Footer/disclaimer openers — once a line begins one of these, the rest of the body is boilerplate and
    /// is dropped. Conservative: only unambiguous legal/auto-generated trailers, never a transaction phrase.
    private static let footerOpeners: [String] = [
        "this email and any attachments", "this message contains confidential",
        "this is an automated message", "please do not reply to this email",
        "disclaimer:", "confidentiality notice", "sent from my iphone", "sent from my ipad",
        "هذه الرسالة سرية", "هذا بريد إلكتروني تلقائي", "الرجاء عدم الرد على هذا البريد",
    ]

    /// Drop the email chrome line-by-line: `>`-quoted reply lines, forwarded `From:`/`Sent:` header blocks,
    /// `On … wrote:` attribution lines, `-- ` signature blocks, and everything from a footer opener onward.
    /// The surviving lines are the actual alert body. Pure line filtering — order is preserved, content of a
    /// kept line is never altered here (whitespace is handled by `collapsingWrapping`).
    static func strippingForwardedChrome(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines)
        var kept: [String] = []
        kept.reserveCapacity(lines.count)

        // Header-prefixed lines are forwarded-envelope chrome ONLY inside a contiguous header block:
        // the leading run of the message, or a run immediately following a forwarded/attribution marker.
        // A bank alert body frequently uses "To:"/"Date:"/"التاريخ:" as *field labels*, so once a real
        // (non-header, non-blank) body line appears the header zone is closed and later header-prefixed
        // lines are kept as content. A blank line inside the zone is tolerated (headers can be spaced).
        var inHeaderZone = true

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let lowered = line.lowercased()

            // Signature delimiter: "-- " on its own line — drop the rest of the message.
            if line == "--" || line == "-- " { break }

            // Footer/disclaimer opener — everything from here down is boilerplate.
            if footerOpeners.contains(where: { lowered.hasPrefix($0) }) { break }

            // Quoted reply line ("> previous text", including ">>" nesting). Drop.
            if line.hasPrefix(">") { continue }

            // Attribution / forwarded-separator line ("On … wrote:", "----- Forwarded Message -----"). Drop,
            // and (re)open a header zone: the forwarded envelope's headers follow such a marker.
            if attributionContains.contains(where: { lowered.contains($0) })
                && (lowered.contains("wrote:") || lowered.contains("forwarded") || lowered.contains("message")
                    || lowered.contains("كتب:") || lowered.contains("توجيه")) {
                inHeaderZone = true
                continue
            }

            let isHeaderPrefixed = chromeLinePrefixes.contains(where: { lowered.hasPrefix($0) })

            if inHeaderZone {
                // Blank line inside the header block: keep the zone open (headers may be blank-separated).
                if line.isEmpty { continue }
                // Forwarded header line ("From: …", "Sent: …", "Subject: …"). Drop while in the block.
                if isHeaderPrefixed { continue }
                // First real body line closes the header zone; from here header-prefixed lines are content.
                inHeaderZone = false
            }

            kept.append(line)
        }

        return kept.joined(separator: "\n")
    }

    // MARK: - Whitespace / wrapping

    /// Collapse the email's hard-wrapping and blank-line runs into the compact shape the SMS templates
    /// expect: each run of intra-line whitespace → one space, runs of blank lines → a single newline, and
    /// every line trimmed. The downstream engine still runs its own `normalize`, so this only fixes the
    /// *email-specific* wrapping (NBSP soup, soft-wrapped sentences) without re-folding digits/Arabic.
    static func collapsingWrapping(_ text: String) -> String {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: #"[^\S\n]+"#, with: " ", options: .regularExpression)
                     .trimmingCharacters(in: .whitespaces) }

        var out: [String] = []
        out.reserveCapacity(lines.count)
        var lastWasBlank = false
        for line in lines {
            if line.isEmpty {
                if !lastWasBlank && !out.isEmpty { out.append("") } // keep at most one blank separator
                lastWasBlank = true
            } else {
                out.append(line)
                lastWasBlank = false
            }
        }
        while out.last == "" { out.removeLast() }
        return out.joined(separator: "\n")
    }
}
