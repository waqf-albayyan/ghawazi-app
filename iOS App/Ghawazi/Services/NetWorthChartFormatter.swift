// B4 — pure chart-prep for the net-worth-over-time line drawn from `NetWorthService.swift`'s persisted
// `NetWorthPoint` series. Kept separate from the SwiftUI view (`UI/Accounts/NetWorthTrendView.swift`) so
// the bucketing/downsampling rule is unit-testable without Swift Charts, which can't be exercised
// headlessly — same split `AdvancedChartsView`/`CashFlowView` use for their gate logic.
import Foundation

/// One plotted point: a date and the net-worth figure at that date. Stays minor-units + currency-code at
/// rest (never a bare `Double`) so it round-trips exactly; only the chart's Y value becomes a `Double` at
/// render time, matching how every other chart in the app converts `Money` for plotting.
public struct NetWorthChartPoint: Hashable, Sendable, Identifiable {
    public let date: Date
    public let netWorthMinor: Int64
    public let currencyCode: String

    public var id: Date { date }
    public var currency: Currency { Currency(code: currencyCode) }
    public var netWorth: Money { Money(amountMinor: netWorthMinor, currency: currency) }

    public init(date: Date, netWorthMinor: Int64, currencyCode: String) {
        self.date = date
        self.netWorthMinor = netWorthMinor
        self.currencyCode = currencyCode
    }
}

/// What the net-worth chart should render, decided purely from the point count — mirrors
/// `AdvancedChartsState`'s pattern so the no-data / one-point / trend cases are each explicit and
/// testable without touching SwiftUI. A single point can't draw a line (misleading), so it gets its own
/// case rather than falling into `.trend`.
public enum NetWorthTrendState: Equatable {
    case empty                        // no recorded points yet
    case single(NetWorthChartPoint)    // exactly one point — show it, but no line
    case trend([NetWorthChartPoint])   // 2+ points — draw the line

    public static func state(_ points: [NetWorthChartPoint]) -> NetWorthTrendState {
        switch points.count {
        case 0:  return .empty
        case 1:  return .single(points[0])
        default: return .trend(points)
        }
    }
}

/// Turns the raw, potentially long-running `NetWorthPoint` series into what the chart should plot.
public enum NetWorthChartFormatter {

    /// Above this many raw points, bucket to one point per calendar month instead of plotting every
    /// reading — otherwise a long daily series (`NetWorthSeries.maxPoints` caps at 730, ~2 years) would
    /// cram 700+ marks onto one small chart. Chosen so a little over a year of daily readings — well
    /// short of the 2-year cap — still plots point-for-point.
    public static let monthlyBucketThreshold = 60

    /// Build chart points from the persisted series. Points are assumed sorted oldest→newest (the
    /// invariant `NetWorthSeries.allPoints()` guarantees). Sparse/irregular gaps between readings need no
    /// special handling here: the view plots on a continuous DATE x-axis, so a gap simply widens that
    /// stretch of the line instead of compressing it the way a categorical axis would.
    public static func chartPoints(from points: [NetWorthPoint], calendar: Calendar = .current) -> [NetWorthChartPoint] {
        guard !points.isEmpty else { return [] }
        guard points.count > monthlyBucketThreshold else {
            return points.map {
                NetWorthChartPoint(date: $0.date, netWorthMinor: $0.assetsMinor - $0.liabilitiesMinor,
                                   currencyCode: $0.currencyCode)
            }
        }
        // Downsample: keep the LATEST reading in each calendar month (the "as of month-end" figure a
        // trend line reads most naturally), preserving oldest→newest order.
        var latestByMonth: [DateComponents: NetWorthPoint] = [:]
        var order: [DateComponents] = []
        for point in points {
            let comps = calendar.dateComponents([.year, .month], from: point.date)
            if latestByMonth[comps] == nil { order.append(comps) }
            latestByMonth[comps] = point   // later points overwrite — points arrive oldest→newest
        }
        return order.compactMap { comps in
            guard let point = latestByMonth[comps] else { return nil }
            return NetWorthChartPoint(date: point.date, netWorthMinor: point.assetsMinor - point.liabilitiesMinor,
                                      currencyCode: point.currencyCode)
        }
    }

    /// A VoiceOver-friendly summary of the whole chart region (mirrors how `CurrencyAmount` collapses a
    /// symbol + digits into one spoken phrase — INF#71). Masked to a placeholder-free "amounts hidden"
    /// phrase under stealth mode rather than reading the real figure, matching `StealthMask`'s intent
    /// without importing the UI-layer type into this pure service.
    public static func accessibilitySummary(points: [NetWorthChartPoint], hidden: Bool) -> String {
        guard let latest = points.last else {
            return String(localized: "Net worth trend chart. No history recorded yet.")
        }
        if hidden {
            return String(localized: "Net worth trend chart. Amounts hidden.")
        }
        let latestAmount = latest.netWorth.displayString(showCode: true)
        guard points.count > 1, let first = points.first else {
            return "\(String(localized: "Net worth trend chart. One reading so far:")) \(latestAmount)."
        }
        // A-1 (audit 2026-08-05): this used to return ONLY the latest reading, while the view applies
        // `.accessibilityElement(children: .ignore)` — which suppresses the per-mark elements. So a
        // VoiceOver user got a single number and no way to reach the rest: the range and the direction,
        // i.e. everything a trend chart exists to convey, were unreachable rather than merely terse.
        // Widened to first→last plus the range, matching the pattern already used for the FX history
        // chart (`TravelSubviews.fxTrendDescription`). Comparison is on `amountMinor` in the latest
        // point's currency, so a mixed-currency series can never mis-order via `Money`'s cross-currency
        // tiebreak; `min`/`max` are reported only when they add something beyond the endpoints.
        let firstAmount = first.netWorth.displayString(showCode: true)
        let direction: String
        if latest.netWorth.amountMinor > first.netWorth.amountMinor {
            direction = String(localized: "trending up", comment: "Spoken net-worth trend direction")
        } else if latest.netWorth.amountMinor < first.netWorth.amountMinor {
            direction = String(localized: "trending down", comment: "Spoken net-worth trend direction")
        } else {
            direction = String(localized: "unchanged overall", comment: "Spoken net-worth trend direction")
        }
        var summary = String(
            localized: "Net worth trend chart. \(points.count) readings, from \(firstAmount) to \(latestAmount), \(direction).",
            comment: "Spoken VoiceOver summary of the net-worth trend chart: reading count, first and last values, and direction"
        )
        // Only mention the extremes when they are not already the endpoints — otherwise it just repeats.
        let low = points.min(by: { $0.netWorth.amountMinor < $1.netWorth.amountMinor })
        let high = points.max(by: { $0.netWorth.amountMinor < $1.netWorth.amountMinor })
        if let low, let high,
           low.netWorth.amountMinor != Swift.min(first.netWorth.amountMinor, latest.netWorth.amountMinor)
            || high.netWorth.amountMinor != Swift.max(first.netWorth.amountMinor, latest.netWorth.amountMinor) {
            summary += " " + String(
                localized: "Low \(low.netWorth.displayString(showCode: true)), high \(high.netWorth.displayString(showCode: true)).",
                comment: "Spoken VoiceOver addendum naming the net-worth chart's lowest and highest readings"
            )
        }
        return summary
    }
}
