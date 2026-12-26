// C-1 (audit 2026-08-05) — the report timezone became a user preference instead of a hardcoded
// `Asia/Muscat`.
//
// The finding: all report bucketing pinned Muscat with no way to change it and nothing on screen saying
// a zone was being applied. Correct for the launch market, silently wrong the day a second market opens
// — for a user in Casablanca (UTC+1) a 9pm purchase lands on tomorrow, shifting "today's spend", month
// boundaries, weekly windows and the pay-cycle anchor.
//
// Pinning itself is NOT the bug and is preserved (ACC-22: bucketing on `Calendar.current` would let a
// travelling user's day boundaries shift under them mid-trip). What changed is *which* zone is pinned.
//
// These tests pin the two things that matter: existing installs must be bit-identical, and the
// preference must actually move a boundary — a setting that changes nothing would be worse than none.
import XCTest
@testable import Ghawazi

final class ReportTimeZonePreferenceTests: XCTestCase {

    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "report-tz-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        // The production accessor reads .standard; make sure no case leaked a value into it.
        UserDefaults.standard.removeObject(forKey: ReportingService.reportTimeZoneDefaultsKey)
        super.tearDown()
    }

    // MARK: - Existing installs are unchanged

    /// The whole safety argument for this change: an install that never touches the setting must bucket
    /// exactly as it did when the zone was a hardcoded `static let`.
    func testUnsetPreferenceResolvesToMuscat() {
        XCTAssertEqual(ReportingService.reportTimeZoneIdentifier(defaults: defaults), "Asia/Muscat")
        XCTAssertEqual(ReportingService.defaultReportTimeZoneIdentifier, "Asia/Muscat")
    }

    /// The pinned Gregorian/Saturday-first shape is part of the contract, independent of the zone —
    /// `FeatureFlags.weekendDays` is the knob for week convention, not this.
    func testResolvedCalendarKeepsGregorianAndSaturdayFirstWeekday() {
        for identifier in ["Asia/Muscat", "Africa/Casablanca", "Europe/London"] {
            let calendar = ReportingService.calendar(forTimeZone: identifier)
            XCTAssertEqual(calendar.identifier, .gregorian, "\(identifier)")
            XCTAssertEqual(calendar.firstWeekday, 7, "\(identifier) must keep the Gulf week convention")
            XCTAssertEqual(calendar.timeZone.identifier, identifier)
        }
    }

    // MARK: - Invalid input fails safe

    /// A hand-edited plist, or a zone retired by a future tzdata update, must fall back to the default.
    /// The dangerous failure would be silently becoming GMT — a 4-hour shift with no signal.
    func testUnknownIdentifierFallsBackToTheDefaultNotGMT() {
        defaults.set("Mars/Olympus_Mons", forKey: ReportingService.reportTimeZoneDefaultsKey)
        XCTAssertEqual(ReportingService.reportTimeZoneIdentifier(defaults: defaults), "Asia/Muscat")

        let calendar = ReportingService.calendar(forTimeZone: "Mars/Olympus_Mons")
        XCTAssertEqual(calendar.timeZone.identifier, "Asia/Muscat",
                       "an unknown zone must fall back to the default, never silently to GMT")
    }

    func testEmptyIdentifierFallsBackToTheDefault() {
        defaults.set("", forKey: ReportingService.reportTimeZoneDefaultsKey)
        XCTAssertEqual(ReportingService.reportTimeZoneIdentifier(defaults: defaults), "Asia/Muscat")
    }

    // MARK: - The preference actually moves a boundary

    /// The finding made concrete. 21:00 on 30 June in Casablanca (UTC+1) is 00:00 on 1 July in Muscat
    /// (UTC+4) — so the SAME instant belongs to June under a Casablanca anchor and to July under a Muscat
    /// one. If this ever stops being true, the preference has become decorative.
    func testTheSameInstantBucketsIntoDifferentMonthsUnderDifferentZones() throws {
        // 2026-06-30 20:00 UTC == 2026-06-30 21:00 Casablanca (+1) == 2026-07-01 00:00 Muscat (+4).
        var utc = DateComponents()
        utc.year = 2026; utc.month = 6; utc.day = 30; utc.hour = 20; utc.minute = 0
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        let instant = try XCTUnwrap(utcCalendar.date(from: utc))

        let muscat = ReportingService.calendar(forTimeZone: "Asia/Muscat")
        let casablanca = ReportingService.calendar(forTimeZone: "Africa/Casablanca")

        XCTAssertEqual(muscat.component(.month, from: instant), 7, "Muscat sees July")
        XCTAssertEqual(muscat.component(.day, from: instant), 1)
        XCTAssertEqual(casablanca.component(.month, from: instant), 6, "Casablanca still sees June")
        XCTAssertEqual(casablanca.component(.day, from: instant), 30)
    }

    /// End-to-end through the real reporting path: the same transaction lands in a different monthly
    /// bucket depending on the anchor. This is the assertion that proves the preference reaches the
    /// numbers a user reads, not just the calendar object.
    func testMonthlyReportBucketsShiftWithTheZone() throws {
        var utc = DateComponents()
        utc.year = 2026; utc.month = 6; utc.day = 30; utc.hour = 20; utc.minute = 0
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(identifier: "UTC")!
        let instant = try XCTUnwrap(utcCalendar.date(from: utc))

        let tx = Transaction(accountId: UUID(),
                             amount: Money(amountMinor: 12_750, currency: .omr),
                             direction: .debit,
                             date: instant)
        let service = ReportingService()

        let muscatReport = service.report(period: .monthly, currency: .omr, transactions: [tx],
                                          calendar: ReportingService.calendar(forTimeZone: "Asia/Muscat"))
        let casablancaReport = service.report(period: .monthly, currency: .omr, transactions: [tx],
                                              calendar: ReportingService.calendar(forTimeZone: "Africa/Casablanca"))

        let muscatBucket = try XCTUnwrap(muscatReport.buckets.first)
        let casablancaBucket = try XCTUnwrap(casablancaReport.buckets.first)

        XCTAssertEqual(muscat(from: muscatBucket.start, component: .month), 7,
                       "under a Muscat anchor the spend belongs to July")
        XCTAssertEqual(casablanca(from: casablancaBucket.start, component: .month), 6,
                       "under a Casablanca anchor the same spend belongs to June")
        // Same money either way — only the bucket moves.
        XCTAssertEqual(muscatBucket.total, casablancaBucket.total)
    }

    // MARK: - The cache does not serve a stale zone

    /// `calendar(forTimeZone:)` caches one entry because it is a default argument on hot analytic paths.
    /// A cache that ignored a changed identifier would make the setting appear to do nothing until relaunch.
    func testCacheReturnsTheRequestedZoneAfterAChange() {
        XCTAssertEqual(ReportingService.calendar(forTimeZone: "Asia/Muscat").timeZone.identifier, "Asia/Muscat")
        XCTAssertEqual(ReportingService.calendar(forTimeZone: "Europe/London").timeZone.identifier, "Europe/London")
        XCTAssertEqual(ReportingService.calendar(forTimeZone: "Asia/Muscat").timeZone.identifier, "Asia/Muscat")
    }

    // MARK: - The picker's list

    /// Every curated identifier must be a zone this OS actually knows, or the picker offers a row that
    /// silently resolves back to the default when selected.
    func testEverySelectableZoneIsRealAndTheDefaultIsOffered() {
        for identifier in ReportingService.selectableReportTimeZoneIdentifiers {
            XCTAssertNotNil(TimeZone(identifier: identifier), "\(identifier) is not a known timezone")
        }
        XCTAssertTrue(ReportingService.selectableReportTimeZoneIdentifiers.contains(ReportingService.defaultReportTimeZoneIdentifier),
                      "the default must be selectable, or a user cannot return to it")
        XCTAssertEqual(Set(ReportingService.selectableReportTimeZoneIdentifiers).count,
                       ReportingService.selectableReportTimeZoneIdentifiers.count,
                       "duplicate rows in the picker")
    }

    /// The picker label must be human-readable and carry the offset — the offset is the thing the user is
    /// actually choosing between.
    func testTimeZoneDisplayNameIsReadableAndCarriesTheOffset() {
        let muscat = SettingsHubView.timeZoneDisplayName("Asia/Muscat", locale: Locale(identifier: "en_US"))
        XCTAssertTrue(muscat.contains("GMT+4"), muscat)
        XCTAssertFalse(muscat.contains("Asia/"), "the raw identifier must not leak into the label: \(muscat)")
        XCTAssertFalse(muscat.contains("_"), "underscores must not leak into the label: \(muscat)")

        // An unknown zone degrades to the identifier rather than crashing or rendering empty.
        XCTAssertEqual(SettingsHubView.timeZoneDisplayName("Mars/Olympus_Mons"), "Mars/Olympus_Mons")
    }

    // MARK: - Helpers

    private func muscat(from date: Date, component: Calendar.Component) -> Int {
        ReportingService.calendar(forTimeZone: "Asia/Muscat").component(component, from: date)
    }

    private func casablanca(from date: Date, component: Calendar.Component) -> Int {
        ReportingService.calendar(forTimeZone: "Africa/Casablanca").component(component, from: date)
    }
}
