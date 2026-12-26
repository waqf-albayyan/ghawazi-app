// Islamic finance — DISPLAY grouping of spend by Hijri month. Aggregation stays Gregorian/Asia-Muscat.
import Foundation

/// One Hijri-month group of spend, for **display only**. The underlying totals are still computed on the
/// Gregorian `ReportingService.reportCalendar` (Asia/Muscat); this type only *relabels* and re-buckets
/// the same day-level sums under the Hijri calendar, so "this month" totals never silently shift with
/// the display calendar (S14-4 discipline). Integer minor units throughout.
public struct HijriMonthGroup: Hashable, Sendable, Identifiable {
    /// Hijri year (e.g. 1447).
    public let hijriYear: Int
    /// Hijri month number, 1…12 (1 = Muharram, 9 = Ramadan, 12 = Dhu al-Hijjah).
    public let hijriMonth: Int
    /// A representative date inside the group (its first covered day), for formatting the label with a
    /// Hijri `Date.FormatStyle`.
    public let representativeDate: Date
    /// Total debit spend that fell in this Hijri month, in the report's currency.
    public let total: Money
    public let count: Int

    public var id: String { "\(hijriYear)-\(hijriMonth)" }

    public init(hijriYear: Int, hijriMonth: Int, representativeDate: Date, total: Money, count: Int) {
        self.hijriYear = hijriYear
        self.hijriMonth = hijriMonth
        self.representativeDate = representativeDate
        self.total = total
        self.count = count
    }

    /// Localized "Ramadan 1447" style label. Arabic month names resolve through the locale.
    public func label(locale: Locale = .current) -> String {
        // Start from an empty date style (no day) and add only year + month so the header reads
        // "Ramadan 1447" — avoids the iOS 18-only `.day(.omitted)` field omission.
        let base = Date.FormatStyle(date: .omitted, time: .omitted)
            .year(.defaultDigits)
            .month(.wide)
        let hijri = HawlClock.hijriCalendar
        let monthYear = DisplayDate.style(
            base,
            preference: .islamicUmmAlQura,
            locale: locale,
            timeZone: hijri.timeZone
        )
        // Format a canonical date built FROM this group's (hijriYear, hijriMonth) so the header can
        // never disagree with the bucket. Formatting `representativeDate` (a Gregorian midnight) could
        // land in the adjacent Hijri month at a Maghrib-based day boundary; this cannot.
        let canonical = hijri.date(from: DateComponents(year: hijriYear, month: hijriMonth, day: 1))
            ?? representativeDate
        return canonical.formatted(monthYear)
    }
}

public extension ReportingService {

    /// The Hijri (Umm al-Qura, Asia/Muscat) calendar used only to *label/group* dates for display. It is
    /// NOT used to compute any total — sums are accumulated at day granularity using the Gregorian
    /// `reportCalendar`, then folded into Hijri months here.
    static let hijriDisplayCalendar = HawlClock.hijriCalendar

    /// Group debit spend by **Hijri month**, for display. Each transaction's day is taken in the
    /// Gregorian Asia/Muscat report calendar (so the day a movement belongs to is unchanged), then mapped
    /// to its Hijri (year, month). Newest group first. Only same-currency debits participate (no FX).
    ///
    /// This is a presentation-layer regrouping: feed it the same transactions a Gregorian monthly report
    /// would see and the per-day money is identical — only the bucket *labels* change.
    ///
    /// J3-05: the filter now mirrors `ReportingService.report`'s spend rule exactly — `excludedFromReports`
    /// and `.declined` transactions are dropped, and `transferCategoryIds` (F4: ATM/CDM/account-to-account
    /// moves) are excluded too. Previously this only checked direction + currency, so an opted-out,
    /// declined, or transfer debit could inflate a Hijri-month total that the equivalent Gregorian report
    /// would never have counted.
    func hijriMonthBreakdown(
        currency: Currency,
        transactions: [Transaction],
        gregorianCalendar: Calendar = ReportingService.reportCalendar,
        hijriCalendar: Calendar = ReportingService.hijriDisplayCalendar,
        in dateRange: ClosedRange<Date>? = nil,
        transferCategoryIds: Set<UUID> = []
    ) -> [HijriMonthGroup] {
        let spend = transactions.filter { tx in
            ReportingService.movement(tx, transferCategoryIds: transferCategoryIds) == .spend && tx.amount.currency == currency
                && (dateRange.map { $0.contains(tx.date) } ?? true)
        }

        // Struct key so (year, month) never round-trips through a string; negative Hijri components
        // (pre-epoch or corrupt dates) that would break a "-"-joined key's split/parse are handled.
        struct MonthKey: Hashable { let y: Int; let m: Int }
        struct Acc { var minor: Int64 = 0; var count = 0; var earliest: Date }
        var byMonth: [MonthKey: Acc] = [:]
        for tx in spend {
            // Day boundary decided by the GREGORIAN report calendar (unchanged), then named in Hijri.
            let day = gregorianCalendar.startOfDay(for: tx.date)
            let comps = hijriCalendar.dateComponents([.year, .month], from: day)
            guard let y = comps.year, let m = comps.month else { continue }
            let key = MonthKey(y: y, m: m)
            if var acc = byMonth[key] {
                // RPT-41-style: saturating add (mirrors ReportingService.saturatingAdd) so a pathological
                // dataset can't silently wrap Int64 and poison the group's total.
                acc.minor = ReportingService.saturatingAdd(acc.minor, tx.amount.amountMinor)
                acc.count += 1
                if day < acc.earliest { acc.earliest = day }
                byMonth[key] = acc
            } else {
                byMonth[key] = Acc(minor: tx.amount.amountMinor, count: 1, earliest: day)
            }
        }

        return byMonth.map { key, acc -> HijriMonthGroup in
            HijriMonthGroup(
                hijriYear: key.y, hijriMonth: key.m, representativeDate: acc.earliest,
                total: Money(amountMinor: acc.minor, currency: currency), count: acc.count
            )
        }
        // Newest Hijri month first (year desc, then month desc).
        .sorted { $0.hijriYear != $1.hijriYear ? $0.hijriYear > $1.hijriYear : $0.hijriMonth > $1.hijriMonth }
    }
}
