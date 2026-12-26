// S14-4 — display-calendar preference + the DisplayDate helper.
import XCTest
@testable import Ghawazi

final class CalendarPreferenceTests: XCTestCase {

    func testIdentifierMapping() {
        XCTAssertEqual(CalendarPreference.gregorian.identifier, .gregorian)
        XCTAssertEqual(CalendarPreference.islamicUmmAlQura.identifier, .islamicUmmAlQura)
        XCTAssertEqual(CalendarPreference.islamicCivil.identifier, .islamicCivil)
        XCTAssertEqual(CalendarPreference.islamicTabular.identifier, .islamicTabular)
        XCTAssertEqual(CalendarPreference.persian.identifier, .persian)
        XCTAssertEqual(CalendarPreference.hebrew.identifier, .hebrew)
        XCTAssertEqual(CalendarPreference.buddhist.identifier, .buddhist)
        XCTAssertEqual(CalendarPreference.japanese.identifier, .japanese)
        XCTAssertEqual(CalendarPreference.coptic.identifier, .coptic)
        XCTAssertEqual(CalendarPreference.ethiopic.identifier, .ethiopicAmeteMihret)
    }

    func testRawValueRoundTripAndNames() {
        for pref in CalendarPreference.allCases {
            XCTAssertEqual(CalendarPreference(rawValue: pref.rawValue), pref)
            XCTAssertFalse(pref.displayNameEn.isEmpty)
            XCTAssertFalse(pref.displayNameAr.isEmpty)
        }
    }

    func testDefaultLeadsWithGregorianThenHijri() {
        XCTAssertEqual(CalendarPreference.allCases.first, .gregorian)        // Oman-first default
        XCTAssertEqual(CalendarPreference.allCases[1], .islamicUmmAlQura)
    }

    func testStyleSetsCalendarAndPreservesTimeZone() {
        let muscat = TimeZone(identifier: "Asia/Muscat")!
        let style = DisplayDate.style(Date.FormatStyle(date: .abbreviated),
                                      preference: .islamicUmmAlQura, timeZone: muscat)
        XCTAssertEqual(style.calendar.identifier, .islamicUmmAlQura)
        XCTAssertEqual(style.timeZone.identifier, "Asia/Muscat")
    }

    func testHijriStringDiffersFromGregorian() {
        // A fixed Gregorian instant; the Hijri rendering must differ (different year/month names).
        let date = Date(timeIntervalSince1970: 1_781_000_000)   // 2026-06-09T...Z
        let en = Locale(identifier: "en")
        let greg = DisplayDate.abbreviated(date, preference: .gregorian, locale: en)
        let hijri = DisplayDate.abbreviated(date, preference: .islamicUmmAlQura, locale: en)
        XCTAssertNotEqual(greg, hijri)
    }

    func testPersistedCalendarDefaultAndReadback() {
        let defaults = UserDefaults(suiteName: "test.calendar.\(UUID().uuidString)")!
        XCTAssertEqual(FeatureFlags.persistedCalendar(defaults: defaults), .gregorian)   // unset ⇒ default
        defaults.set(CalendarPreference.islamicUmmAlQura.rawValue, forKey: FeatureFlags.calendarPreferenceKey)
        XCTAssertEqual(FeatureFlags.persistedCalendar(defaults: defaults), .islamicUmmAlQura)
    }
}
