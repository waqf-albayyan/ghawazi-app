// L3 — order-constrained positional extraction (docs/Plans/2026-07-27-layered-parser-spec.md §4, L3).
import Foundation

/// The layer that resolves three defects structurally via an ORDER constraint rather than a negative
/// regex: amount → account → institution → balance must appear in that relative position in the message
/// (spec §4, L3, directive "amount → account → institution → balance"). Reuses the same shared
/// `ParseLayerStage` contract `AnchoredLayer`/`KeywordLayer` conform to.
///
/// Deliberately narrower than L4 (`SalvageLayer`): every amount/balance candidate must be **currency-
/// adjacent** and every account candidate must be **masked or a bare long digit run** — no arbitrary bare
/// number is ever eligible for either slot. That narrowness is what makes the order constraint safe: a
/// phone number, a reference id, or (once the shared `context.dateBlanked` has done its job) a date
/// fragment is simply never a *candidate* in the first place, so the ordering only has to arbitrate
/// between figures that already look like money or an account number.
///
/// The date rule is independent of the amount→account→institution→balance chain (spec §4, L3): every
/// numeric/ISO/month-name date-shaped token in the message is a candidate, and the **earliest in the text
/// that also falls inside a plausible transaction window** (`now − 10y … now + 1y`) wins — never the first
/// match regardless of plausibility. That is what stops a stray `01-02-9999` reference elsewhere in the
/// message from being read as the date (defect A-6).
///
/// LP-6 parity fix: month-name dates (`19-JUN`, `18-Jun-2026`, `JUN 16, 2026`) ARE modelled here, reusing
/// `HeuristicParser.monthStem`/`monthNameFormats` — the identical patterns `HeuristicParser.date(in:)`
/// (and hence `SalvageLayer`, which calls it) already use, so the parsed VALUE is unchanged from before.
/// Without this, a month-name-only date (common on Bank Nizwa/Sohar International alerts, which print
/// `dd-MMM` rather than `dd/MM/yyyy`) fell through every time to `SalvageLayer`'s 0.35 score even though
/// the extraction is exactly as reliable as the numeric/ISO case — dragging a fully-resolved parse's
/// `overallConfidence` to the salvage floor and tripping the parity harness's "layered score must never be
/// lower than legacy's" invariant (spec §9.2) on any message whose only date is month-named.
///
/// **Coordinate space (FIX 7c).** The order constraint only means anything if every candidate's
/// `position` is measured in the SAME string. Before this fix, four different strings fed the four
/// slots: `amountSearchText` (a *length-changing* balance-label blank of `dateBlanked`), plain
/// `dateBlanked` (account + balance), `context.folded` (institution — Arabic-folded, which DROPS
/// harakāt/tatweel and so can be shorter than every other string), and `context.normalized` (date). On an
/// Arabic message carrying harakāt, folding shifts every offset after the diacritic, so "field N appears
/// after field N-1" was comparing incomparable coordinates. The fix: `context.dateBlanked` is the one
/// canonical string every locator's position is now expressed in —
/// `TemplateRegex.blankMatches` (unlike a naive `replacingOccurrences(with: " ")`) blanks a match with a
/// same-length run of spaces, so `amountSearchText`'s offsets stay identical to `dateBlanked`'s (and, by
/// the same token, `context.normalized`'s, since `dateBlanked` never changes length relative to it
/// either) — and institution mentions are now found by running a **diacritic-tolerant pattern**
/// (`TemplateRegex.diacriticTolerantPattern`) directly against `context.dateBlanked`, rather than folding
/// the text and searching a shorter derivative.
struct PositionalLayer: ParseLayerStage {
    let layer: ParseLayer = .positional

    func apply(to parse: inout LayeredParse, context: ParseContext) {
        let currency = TemplateRegex.detectCurrency(in: context.normalized, alreadyNormalized: true)

        // Blank any BALANCE-labelled figure before hunting for amount candidates — mirrors
        // `AnchoredLayer`/`HeuristicParser.amount(in:...)` — so a pure balance notice ("Your balance is
        // OMR 100.000") can never have its one figure double-booked as both amount and balance.
        // FIX 7c: `blankMatches` (not `replacingOccurrences(with: " ")`) so the blanked span keeps its
        // original length — `amountSearchText`'s offsets stay index-identical to `context.dateBlanked`'s.
        let amountSearchText = TemplateRegex.blankMatches(
            in: context.dateBlanked, pattern: HeuristicParser.balanceLabelPattern, caseInsensitive: true)

        let amountCandidates = Self.currencyAdjacentFigures(in: amountSearchText, currency: currency)
        let accountCandidates = Self.accountCandidates(in: context.dateBlanked)
        // FIX 7c: search institution mentions directly in `context.dateBlanked` (the same canonical
        // coordinate space as every other candidate here) via a diacritic-tolerant PATTERN, instead of
        // folding the TEXT (`context.folded`) — folding can drop harakāt/tatweel and shift every later
        // offset, which is exactly the bug this fix addresses.
        let institutionCandidates = Self.institutionMentions(in: context.dateBlanked)
        // Balance candidates are searched over the UNBLANKED dateBlanked text — the balance IS (often)
        // exactly the labelled figure the amount search above deliberately excluded. Currency-adjacent
        // figures cover a balance restated WITH its own currency token ("Bal OMR 100.000"); `labelledBalanceFigures`
        // additionally covers a balance stated by LABEL alone with no currency beside it ("الرصيد 44.000")
        // — common once the currency was already given earlier with the transaction amount and the bank
        // doesn't repeat it. Merged and re-sorted into one candidate list, same coordinate space as every
        // other L3 slot.
        let balanceCandidates = (Self.currencyAdjacentFigures(in: context.dateBlanked, currency: currency)
            + Self.labelledBalanceFigures(in: context.dateBlanked, currency: currency))
            .sorted { $0.position < $1.position }

        // The order constraint tracks the ACTUAL text position of whichever value ends up in each slot,
        // whether an earlier (higher-precision) layer already filled it or this layer fills it fresh.
        // Without that, a field L1/L2 already resolved would leave the cursor stuck at -1 and defeat the
        // whole point of the constraint for every later slot in this pass.
        var cursor = -1

        if let existing = parse.amount {
            cursor = existing.position
        } else if let a = amountCandidates.first(where: { $0.position > cursor }),
                  !Self.isLoneBalanceFigure(a, among: amountCandidates, parse: parse, context: context) {
            parse.fillAmount(LayeredField(value: a.value, layer: .positional, position: a.position))
            cursor = a.position
        }

        if let existing = parse.accountRef {
            cursor = max(cursor, existing.position)
        } else if let c = accountCandidates.first(where: { $0.position > cursor }) {
            parse.fillAccountRef(LayeredField(value: c.value, layer: .positional, position: c.position))
            cursor = c.position
        }

        if let existing = parse.institution {
            cursor = max(cursor, existing.position)
        } else if let i = institutionCandidates.first(where: { $0.position > cursor }) {
            parse.fillInstitution(LayeredField(value: i.value, layer: .positional, position: i.position))
            cursor = i.position
        }
        // institution may legitimately stay absent (spec §4, L3) — that is not an error, it is exactly
        // the `missing: [.institution]` case the review row focuses on.

        if parse.balance == nil {
            let amountPosition = parse.amount?.position
            if let b = balanceCandidates.first(where: { $0.position > cursor && $0.position != amountPosition }) {
                parse.fillBalance(LayeredField(value: b.value, layer: .positional, position: b.position))
            }
        }

        if parse.date == nil, let d = Self.bestDateCandidate(in: context.normalized) {
            parse.fillDate(LayeredField(value: d.value, layer: .positional, position: d.position))
        }
    }

    // MARK: - Candidate type

    struct Positioned<T> {
        let value: T
        let position: Int
    }

    // MARK: - Amount / balance candidates: a currency token adjacent on EITHER side (RTL, spec §6.3)

    static func currencyAdjacentFigures(in text: String, currency: Currency) -> [Positioned<Money>] {
        let cur = TemplateRegex.omr
        let isoCur = TemplateRegex.foreignISO
        let figure = #"([\d,]+(?:\.\d+)?)"#
        let patterns = [
            #"\#(cur)\s*\#(figure)"#, #"\#(isoCur)\s*\#(figure)"#,   // currency BEFORE the figure
            #"\#(figure)\s*\#(cur)"#, #"\#(figure)\s*\#(isoCur)"#    // currency AFTER the figure (RTL)
        ]
        var out: [Positioned<Money>] = []
        for pattern in patterns {
            for hit in Self.allGroupsWithPositions(in: text, pattern: pattern) {
                guard TemplateRegex.commaGroupingIsUnambiguous(hit.value),
                      let money = try? Money(decimalString: hit.value.replacingOccurrences(of: ",", with: ""),
                                             currency: currency) else { continue }
                out.append(Positioned(value: money, position: hit.position))
            }
        }
        return out.sorted { $0.position < $1.position }
    }

    /// A balance stated by LABEL alone ("الرصيد 44.000", "Bal 100.000") with no currency token beside
    /// the figure — the currency was already given once earlier in the message (with the transaction
    /// amount), so the bank never repeats it for the balance. `currencyAdjacentFigures` alone would miss
    /// this shape entirely (no currency token anywhere near the figure); reusing
    /// `HeuristicParser.balanceLabelPattern` (the same label vocabulary + short gap `HeuristicParser.
    /// balance(in:...)` anchors on for exactly this reason) recovers it as an ordinary L3 candidate,
    /// positioned in the same `text` coordinate space as every other candidate here.
    static func labelledBalanceFigures(in text: String, currency: Currency) -> [Positioned<Money>] {
        Self.allGroupsWithPositions(in: text, pattern: HeuristicParser.balanceLabelPattern).compactMap { hit in
            guard TemplateRegex.commaGroupingIsUnambiguous(hit.value),
                  let money = try? Money(decimalString: hit.value.replacingOccurrences(of: ",", with: ""),
                                         currency: currency) else { return nil }
            return Positioned(value: money, position: hit.position)
        }
    }

    /// Bug fix (LP-4 parity harness): `amountSearchText` above only excludes a balance figure that
    /// `HeuristicParser.balanceLabelPattern`'s narrow same-clause gap can actually reach — a real balance
    /// sentence with an account-reference clause between the label and the figure ("Balance **for card
    /// ending 5678** is OMR 845.200") sits outside that gap, so the figure survives into `amountCandidates`
    /// looking like an ordinary unlabelled amount. Catching that WITHOUT narrowing this layer's deliberate
    /// no-direction-required design needs a narrow condition. A card alert can identify an amount
    /// without a direction keyword. Only refuse a candidate that is the sole currency figure in the
    /// whole message (so a message with a separate, correctly-anchored balance figure elsewhere is
    /// untouched), with no direction resolved, no transaction-shaped cue anywhere (`KeywordLayer.
    /// hasAnyDirectionCue`), and a bare "balance"/"available" word earlier in the text than the figure —
    /// i.e. exactly the balance-enquiry shape, never a message that also carries transaction wording.
    private static func isLoneBalanceFigure(_ candidate: Positioned<Money>, among all: [Positioned<Money>],
                                            parse: LayeredParse, context: ParseContext) -> Bool {
        guard all.count == 1, parse.direction == nil,
              !KeywordLayer.hasAnyDirectionCue(folded: context.folded) else { return false }
        // FIX 7c: `candidate.position` is measured in `context.dateBlanked`'s coordinate space (it came
        // from `currencyAdjacentFigures(in: amountSearchText, ...)`, a `dateBlanked` derivative) — the loose
        // balance-word search must run in that SAME space, not `context.folded` (which can be a different,
        // shorter string once harakāt/tatweel are present), or this comparison is the same
        // incomparable-coordinates bug the rest of this layer was fixed for.
        return Self.allGroupsWithPositions(in: context.dateBlanked, pattern: looseBalanceWordPattern)
            .contains { $0.position < candidate.position }
    }

    /// Just the label VOCABULARY `HeuristicParser.balanceLabelPattern` anchors on — no trailing figure, no
    /// gap limit — used only to detect "a balance word appears somewhere before this candidate", not to
    /// capture a value (the anchored/narrow-gap pattern still owns that).
    private static let looseBalanceWordPattern = #"\b(bal(?:ance)?|avail(?:able)?|الرصيد|رصيد|المتاح|متاح)\b"#

    // MARK: - Account candidates: masked runs or bare long digit runs, unlabeled (spec §4, L3)

    static func accountCandidates(in text: String) -> [Positioned<String>] {
        var out: [Positioned<String>] = []
        for hit in Self.allGroupsWithPositions(in: text, pattern: #"\b([0-9Xx\*]*[Xx\*][0-9Xx\*]*\d[0-9Xx\*]*)\b"#) {
            if let digits = Self.lastFourDigits(hit.value) { out.append(Positioned(value: digits, position: hit.position)) }
        }
        // Fully-numeric long run with no mask (a phone number, a bare PAN/reference) — same >=6-digit
        // floor `HeuristicParser.account` uses so a short reference/PIN-length run isn't mistaken for an
        // account. Decimal amounts are blanked first so an amount's integer part is never a candidate.
        // FIX 7c: length-preserving blank so `blanked`'s offsets stay identical to `text`'s (this
        // function's own coordinate space, shared with every other L3 candidate).
        let blanked = TemplateRegex.blankMatches(in: text, pattern: #"\d[\d,]*\.\d{1,3}"#)
        for hit in Self.allGroupsWithPositions(in: blanked, pattern: #"\b(\d{6,})\b"#) {
            if let digits = Self.lastFourDigits(hit.value) { out.append(Positioned(value: digits, position: hit.position)) }
        }
        return out.sorted { $0.position < $1.position }
    }

    private static func lastFourDigits(_ token: String) -> String? {
        let digits = token.filter(\.isNumber)
        guard !digits.isEmpty else { return nil }
        return String(digits.suffix(4))
    }

    // MARK: - Institution candidates (spec §6.2) — same catalogue `AnchoredLayer` uses

    private static let institutionNames: [(bankId: String, names: [String])] = [
        ("bank-muscat", [TemplateRegex.foldArabicForMatch("بنك مسقط"), "bank muscat", "bankmuscat"]),
        ("bank-dhofar", [TemplateRegex.foldArabicForMatch("بنك ظفار"), "bank dhofar"]),
        ("bank-nizwa", [TemplateRegex.foldArabicForMatch("بنك نزوى"), "bank nizwa"]),
        ("alizz", [TemplateRegex.foldArabicForMatch("بنك العز"), "alizz islamic", "alizz"]),
        ("sohar-international", [TemplateRegex.foldArabicForMatch("بنك صحار"), "sohar international"]),
        ("meethaq", [TemplateRegex.foldArabicForMatch("ميثاق"), "meethaq"])
    ]

    /// FIX 7c: `canonical` is the SAME coordinate space every other L3 candidate is positioned in
    /// (`context.dateBlanked`, index-identical to `context.normalized`) — NOT `context.folded`. Each
    /// `institutionNames` entry is already an ASCII-folded literal (the Arabic ones were folded once at
    /// declaration, above), so `TemplateRegex.diacriticTolerantPattern` turns it into a pattern that
    /// tolerates interspersed harakāt/tatweel and letter variants IN THE MATCH, rather than requiring the
    /// TEXT itself to be folded (which drops those characters and shifts every later offset — the bug
    /// this fix addresses).
    static func institutionMentions(in canonical: String) -> [Positioned<String>] {
        var out: [Positioned<String>] = []
        let full = NSRange(canonical.startIndex..., in: canonical)
        for entry in institutionNames {
            for name in entry.names {
                guard let regex = try? NSRegularExpression(
                    pattern: TemplateRegex.diacriticTolerantPattern(name), options: [.caseInsensitive]
                ) else { continue }
                for match in regex.matches(in: canonical, range: full) {
                    out.append(Positioned(value: entry.bankId, position: match.range.location))
                }
            }
        }
        return out.sorted { $0.position < $1.position }
    }

    // MARK: - Date: candidate-then-validate over the numeric + ISO + month-name families (spec §4, L3)
    //
    // This layer's job: prefer a WINDOW-VALID candidate — of ANY family — over a positionally-earlier
    // absurd one when several date-shaped tokens are present (defect A-6), rather than a family-priority
    // "first family that matches, however implausible" rule. A message whose only date-shaped token
    // parses to nothing plausible in ANY family still falls through to `SalvageLayer`, which reuses the
    // legacy `HeuristicParser.date(in:)` cascade unconditionally (no window check) as the final catch-all.

    /// A parsed date is only trusted here when it falls in a plausible transaction window,
    /// `now − 10y … now + 1y` (spec §4, L3). Anything outside is not a candidate — treated the same as
    /// "didn't parse" — so an absurd year never reaches even `.positional` confidence.
    static func isPlausible(_ date: Date, now: Date = Date()) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Muscat") ?? .gmt
        guard let lowerBound = calendar.date(byAdding: .year, value: -10, to: now),
              let upperBound = calendar.date(byAdding: .year, value: 1, to: now) else { return true }
        return date >= lowerBound && date <= upperBound
    }

    static func bestDateCandidate(in normalized: String) -> Positioned<Date>? {
        var candidates: [Positioned<Date>] = []

        // The message's first colon time-of-day, captured once and combined into every date-family
        // candidate below — mirrors `HeuristicParser.date(in:)`/`dateCombiningTime`'s time-capture-and-
        // append approach, so a message with an explicit time parses with that time under L3 too, rather
        // than silently defaulting to midnight (which `TemplateRegex.parseDate` fills in for any format
        // that supplies no time component).
        let time = TemplateRegex.firstGroup(in: normalized, pattern: #"\b(\d{1,2}:\d{2}(?::\d{2})?\s?(?:[AaPp][Mm])?)\b"#,
                                            alreadyNormalized: true)?.uppercased()

        // Family 1: numeric day-first, `/` or `-` separated (dd/MM/yyyy, dd-MM-yyyy, 2- or 4-digit year).
        for hit in allGroupsWithPositions(in: normalized, pattern: #"\b(\d{1,2}[/\-]\d{1,2}[/\-]\d{2,4})\b"#) {
            let separator: Character = hit.value.contains("-") ? "-" : "/"
            let yearDigits = hit.value.split(whereSeparator: { $0 == "/" || $0 == "-" }).last?.count ?? 4
            let format = "d\(separator)M\(separator)" + (yearDigits <= 2 ? "yy" : "yyyy")
            if let date = parseDateCombiningTime(hit.value, dateFormats: [format], time: time) {
                candidates.append(Positioned(value: date, position: hit.position))
            }
        }

        // Family 2: ISO year-first (yyyy-MM-dd / yyyy/MM/dd).
        for hit in allGroupsWithPositions(in: normalized, pattern: #"\b(\d{4}[/\-]\d{1,2}[/\-]\d{1,2})\b"#) {
            let separator: Character = hit.value.contains("-") ? "-" : "/"
            if let date = parseDateCombiningTime(hit.value, dateFormats: ["yyyy\(separator)M\(separator)d"], time: time) {
                candidates.append(Positioned(value: date, position: hit.position))
            }
        }

        // Family 3: month-name, day-first — `16 JUN 2026`, `16-Jun-26`, `16 June 2026`, year-less `16 JUN`
        // (re-anchored to the nearest current-era year by `parseDate`, PARSE-04). Identical pattern +
        // format selection to `HeuristicParser.date(in:)`'s own family 3, so a candidate this finds parses
        // to the SAME value the legacy cascade would produce for it.
        for hit in allGroupsWithPositions(
            in: normalized,
            pattern: #"\b(\d{1,2}[-\s]+\#(HeuristicParser.monthStem)[a-z]*\.?(?:[-\s,]+\d{2,4}(?!:))?)\b"#
        ) {
            let cleaned = hit.value.replacingOccurrences(of: ",", with: " ")
            let formats = HeuristicParser.monthNameFormats(token: cleaned, dayFirst: true)
            if let date = parseDateCombiningTime(cleaned, dateFormats: formats, time: time) {
                candidates.append(Positioned(value: date, position: hit.position))
            }
        }

        // Family 4: month-name, month-first — `JUN 16, 2026`. Mirrors `HeuristicParser.date(in:)` family 4.
        for hit in allGroupsWithPositions(
            in: normalized,
            pattern: #"\b(\#(HeuristicParser.monthStem)[a-z]*\.?\s+\d{1,2}(?:\s*,?\s*\d{2,4}(?!:))?)\b"#
        ) {
            let cleaned = hit.value.replacingOccurrences(of: ",", with: " ")
            let formats = HeuristicParser.monthNameFormats(token: cleaned, dayFirst: false)
            if let date = parseDateCombiningTime(cleaned, dateFormats: formats, time: time) {
                candidates.append(Positioned(value: date, position: hit.position))
            }
        }

        // Earliest-in-text candidate that survives the plausibility window wins; an out-of-window
        // candidate is simply not eligible here (not "the best we've got at a discount") — that discount,
        // if any, is L4's job.
        return candidates
            .filter { isPlausible($0.value) }
            .sorted { $0.position < $1.position }
            .first
    }

    /// Mirrors `HeuristicParser.dateCombiningTime`: when a time-of-day was captured, each date format is
    /// expanded with the 24-hour and 12-hour variants and parsed as `"<dayToken> <time>"`; without one,
    /// the date-only format parses directly (midnight fill from the fixed reference).
    private static func parseDateCombiningTime(_ dayToken: String, dateFormats: [String], time: String?) -> Date? {
        guard let time else {
            return TemplateRegex.parseDate(dayToken, formats: dateFormats, alreadyNormalized: true)
        }
        let withTime = dateFormats.flatMap {
            ["\($0) H:mm:ss", "\($0) H:mm",
             "\($0) h:mm:ss a", "\($0) h:mm a"]
        }
        return TemplateRegex.parseDate("\(dayToken) \(time)", formats: withTime, alreadyNormalized: true)
    }

    // MARK: - Small local helper

    /// Every full match's capture group 1, WITH its UTF-16 offset — `TemplateRegex.allMatches` reports no
    /// position, and `AnchoredLayer`'s single-match position helper is file-private. Same compiled-regex
    /// cache underneath (`TemplateRegex.compiled`), so this adds no new compilation cost.
    static func allGroupsWithPositions(in text: String, pattern: String) -> [Positioned<String>] {
        guard let regex = TemplateRegex.compiled(pattern, caseSensitive: false) else { return [] }
        let full = NSRange(text.startIndex..., in: text)
        var out: [Positioned<String>] = []
        for match in regex.matches(in: text, range: full) {
            guard match.numberOfRanges > 1 else { continue }
            let groupRange = match.range(at: 1)
            guard groupRange.location != NSNotFound, let range = Range(groupRange, in: text) else { continue }
            out.append(Positioned(value: String(text[range]).trimmingCharacters(in: .whitespaces), position: groupRange.location))
        }
        return out
    }
}
