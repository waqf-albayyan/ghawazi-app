// S14-4 — user-selectable DISPLAY calendar (Gregorian / Hijri Umm al-Qura / other in-use variants).
//
// Display-only by design: every aggregation/bucketing path stays on `ReportingService.reportCalendar`
// (Gregorian, Asia/Muscat). This type only changes how a `Date` is *rendered* in rows, detail, and
// report labels — never how "this month"/"this week" totals are computed. The preference persists via
// `FeatureFlags.calendarPreference`; all date-display sites route through the `DisplayDate` helper so a
// single switch flips the whole app coherently (and Arabic/RTL month names resolve via the locale).
import Foundation

/// The calendar system used to *display* dates. Oman-first ordering: Gregorian and the Umm al-Qura
/// Hijri calendar lead (the default and the most-used options), followed by other calendars in real
/// regional use. Raw values are persisted in UserDefaults, so they are frozen.
public enum CalendarPreference: String, Codable, CaseIterable, Sendable {
    case gregorian
    case islamicUmmAlQura
    case islamicCivil
    case islamicTabular
    case persian
    case hebrew
    case buddhist
    case japanese
    case coptic
    case ethiopic

    /// The Foundation calendar that backs this preference.
    public var identifier: Calendar.Identifier {
        switch self {
        case .gregorian:        return .gregorian
        case .islamicUmmAlQura: return .islamicUmmAlQura
        case .islamicCivil:     return .islamicCivil
        case .islamicTabular:   return .islamicTabular
        case .persian:          return .persian
        case .hebrew:           return .hebrew
        case .buddhist:         return .buddhist
        case .japanese:         return .japanese
        case .coptic:           return .coptic
        case .ethiopic:         return .ethiopicAmeteMihret
        }
    }

    /// English display name for the Settings picker.
    public var displayNameEn: String {
        switch self {
        case .gregorian:        return "Gregorian"
        case .islamicUmmAlQura: return "Hijri (Umm al-Qura)"
        case .islamicCivil:     return "Hijri (Civil)"
        case .islamicTabular:   return "Hijri (Tabular)"
        case .persian:          return "Persian (Solar Hijri)"
        case .hebrew:           return "Hebrew"
        case .buddhist:         return "Buddhist"
        case .japanese:         return "Japanese"
        case .coptic:           return "Coptic"
        case .ethiopic:         return "Ethiopian"
        }
    }

    /// Arabic display name — Arabic is first-class.
    public var displayNameAr: String {
        switch self {
        case .gregorian:        return "ميلادي"
        case .islamicUmmAlQura: return "هجري (أم القرى)"
        case .islamicCivil:     return "هجري (حسابي)"
        case .islamicTabular:   return "هجري (جدولي)"
        case .persian:          return "فارسي (هجري شمسي)"
        case .hebrew:           return "عبري"
        case .buddhist:         return "بوذي"
        case .japanese:         return "ياباني"
        case .coptic:           return "قبطي"
        case .ethiopic:         return "إثيوبي"
        }
    }

    /// Localized name, mirroring `Tier.displayName(locale:)` (Arabic for `ar`, else English).
    public func displayName(locale: Locale = .current) -> String {
        locale.language.languageCode?.identifier == "ar" ? displayNameAr : displayNameEn
    }
}

/// The single date-display helper every user-facing site routes through. Pure and `@MainActor`-free so
/// the off-main-actor row-building path (`TransactionListView.makeRows`) can use it too.
///
/// It takes a *base* `Date.FormatStyle` (so callers keep their chosen date/time fields) and overlays
/// the chosen calendar + locale, preserving the caller's time zone. This keeps the report-label
/// time zone (Asia/Muscat) intact while switching only the calendar system that names the date.
public enum DisplayDate {

    /// Restyle a base format style onto the chosen display calendar. The caller's `timeZone` (when
    /// supplied) is preserved so report labels still align with Gregorian bucket boundaries; only the
    /// rendered calendar system changes.
    public static func style(
        _ base: Date.FormatStyle,
        preference: CalendarPreference,
        locale: Locale = .current,
        timeZone: TimeZone? = nil
    ) -> Date.FormatStyle {
        var styled = base
        styled.calendar = Calendar(identifier: preference.identifier)
        styled.locale = locale
        if let timeZone { styled.timeZone = timeZone }
        return styled
    }

    /// Convenience: an abbreviated date string (e.g. transaction rows, liability due dates) under the
    /// chosen display calendar.
    public static func abbreviated(
        _ date: Date,
        preference: CalendarPreference,
        locale: Locale = .current
    ) -> String {
        date.formatted(style(Date.FormatStyle(date: .abbreviated, time: .omitted),
                             preference: preference, locale: locale))
    }
}

// MARK: - NF-097 — Hijri (non-Gregorian) date *entry*

/// Entry-only calendar conversion for manual transaction and sadaqah/zakat forms.
///
/// The app stores every `Date` on the Gregorian reporting calendar (Asia/Muscat); `DisplayDate` only
/// changes how those dates are *rendered*. NF-097 closes the matching gap on the *input* side: when the
/// user picks a non-Gregorian display calendar (e.g. Hijri Umm al-Qura), the date **picker** should also
/// speak that calendar, then convert the chosen day back to a Gregorian `Date` for storage.
///
/// This helper is the deterministic conversion core. It is pure, `@MainActor`-free, and additive — a
/// form view binds its picker to ``components(of:preference:in:)`` for editing and calls
/// ``gregorianDate(from:preference:in:)`` to obtain the Gregorian `Date` it persists. Storage therefore
/// stays Gregorian-anchored; only the entry surface speaks Hijri.
public enum HijriDateEntry {

    /// Year / month / day in the *display* calendar — the three fields an entry picker edits.
    /// Plain `Int`s so a SwiftUI form can bind steppers/wheels without importing Foundation calendars.
    public struct Components: Equatable, Sendable {
        public var year: Int
        public var month: Int
        public var day: Int

        public init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }
    }

    /// Whether a Hijri-aware entry mode should be offered at all. Gregorian needs no conversion, so the
    /// existing native picker is used as-is; any other preference enables the mapped entry path.
    ///
    /// Mirrors the spec gate: *"gated on `CalendarPreference != .gregorian`"*.
    public static func isEntryConversionEnabled(for preference: CalendarPreference) -> Bool {
        preference != .gregorian
    }

    /// A `Calendar` for the chosen display system, anchored to the reporting time zone so a chosen
    /// calendar day maps to the same civil day used by every aggregation path.
    ///
    /// `timeZone` defaults to Asia/Muscat (the reporting zone) and falls back to the device zone only if
    /// that identifier is somehow unavailable, so entry never silently shifts a day across a boundary.
    public static func calendar(
        for preference: CalendarPreference,
        locale: Locale = .current,
        timeZone: TimeZone? = nil
    ) -> Calendar {
        var cal = Calendar(identifier: preference.identifier)
        cal.locale = locale
        cal.timeZone = timeZone ?? TimeZone(identifier: "Asia/Muscat") ?? .current
        return cal
    }

    /// Decompose a stored Gregorian `Date` into the display calendar's year/month/day — the values an
    /// entry picker shows when the user opens an existing record for editing.
    public static func components(
        of gregorianDate: Date,
        preference: CalendarPreference,
        in timeZone: TimeZone? = nil,
        locale: Locale = .current
    ) -> Components {
        let cal = calendar(for: preference, locale: locale, timeZone: timeZone)
        let dc = cal.dateComponents([.year, .month, .day], from: gregorianDate)
        return Components(year: dc.year ?? 1, month: dc.month ?? 1, day: dc.day ?? 1)
    }

    /// Reconstruct the Gregorian `Date` to **store** from display-calendar components the user entered.
    ///
    /// This is the Hijri→Gregorian conversion the spec calls for: the components are interpreted in the
    /// chosen calendar (at noon, to stay clear of DST/midnight edges), and the resulting instant is a
    /// plain `Date` on the absolute timeline — i.e. Gregorian-anchored storage. Returns `nil` for a
    /// component triple the calendar cannot resolve (e.g. an out-of-range month) so the caller can keep
    /// the user on the picker rather than persist a bogus date.
    public static func gregorianDate(
        from components: Components,
        preference: CalendarPreference,
        in timeZone: TimeZone? = nil,
        locale: Locale = .current
    ) -> Date? {
        let cal = calendar(for: preference, locale: locale, timeZone: timeZone)
        var dc = DateComponents()
        dc.year = components.year
        dc.month = components.month
        dc.day = components.day
        dc.hour = 12
        dc.minute = 0
        guard let date = cal.date(from: dc) else { return nil }
        // Round-trip guard: reject components the calendar silently "rolled" (e.g. day 31 of a 29-day
        // Hijri month) so entry stays faithful to what the user typed.
        let back = cal.dateComponents([.year, .month, .day], from: date)
        guard back.year == components.year, back.month == components.month, back.day == components.day else {
            return nil
        }
        return date
    }

    /// Number of days in a given display-calendar month — drives a day picker's upper bound so the user
    /// cannot pick day 30 of a 29-day Hijri month. Returns `nil` if the year/month pair is invalid.
    public static func daysInMonth(
        year: Int,
        month: Int,
        preference: CalendarPreference,
        in timeZone: TimeZone? = nil,
        locale: Locale = .current
    ) -> Int? {
        let cal = calendar(for: preference, locale: locale, timeZone: timeZone)
        var dc = DateComponents()
        dc.year = year
        dc.month = month
        dc.day = 1
        guard let first = cal.date(from: dc),
              let range = cal.range(of: .day, in: .month, for: first) else { return nil }
        return range.count
    }

    /// Localized month names for the display calendar — labels a month picker without each form
    /// re-deriving them. Index `0` is month 1. Falls back to a numeric label if a symbol is missing.
    public static func monthSymbols(
        for preference: CalendarPreference,
        locale: Locale = .current
    ) -> [String] {
        let cal = calendar(for: preference, locale: locale)
        let fmt = DateFormatter()
        fmt.calendar = cal
        fmt.locale = locale
        let symbols = fmt.standaloneMonthSymbols ?? fmt.monthSymbols
        if let symbols, !symbols.isEmpty { return symbols }
        let count = cal.maximumRange(of: .month)?.count ?? 12
        return (1...count).map { String($0) }
    }

    /// A full display-calendar date string for an entered `Components` triple (e.g. a confirmation
    /// label under the picker). Returns the rendered string, or an empty string if the triple is invalid.
    public static func longString(
        for components: Components,
        preference: CalendarPreference,
        in timeZone: TimeZone? = nil,
        locale: Locale = .current
    ) -> String {
        guard let date = gregorianDate(from: components, preference: preference, in: timeZone, locale: locale)
        else { return "" }
        return date.formatted(
            DisplayDate.style(Date.FormatStyle(date: .long, time: .omitted),
                              preference: preference, locale: locale, timeZone: timeZone)
        )
    }
}
