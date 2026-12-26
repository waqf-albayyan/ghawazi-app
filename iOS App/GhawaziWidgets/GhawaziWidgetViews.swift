// FB1-60 — widget timeline provider, entry, theme, and the SwiftUI views.
//
// The widget renders ENTIRELY from the App Group snapshot the app writes (WidgetSnapshot /
// WidgetSnapshotStore, shared with the app target). All families ignore legacy tier metadata.
import WidgetKit
import SwiftUI
import UIKit

// MARK: - Timeline

struct GhawaziEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct GhawaziTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> GhawaziEntry {
        GhawaziEntry(date: Date(), snapshot: .placeholder)
    }
    func getSnapshot(in context: Context, completion: @escaping (GhawaziEntry) -> Void) {
        completion(GhawaziEntry(date: Date(), snapshot: WidgetSnapshotStore.read() ?? .placeholder))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<GhawaziEntry>) -> Void) {
        let base = WidgetSnapshotStore.read() ?? .placeholder
        let now = Date()
        // J5-09: `reportCalendar` pins to the zone the app used to compute `todaySpend` (e.g.
        // Asia/Muscat) when the snapshot carries one, instead of the device's `Calendar.current` zone —
        // otherwise the app and widget can disagree about when "today" starts/ends for a user off
        // UTC+4. Defined on `WidgetSnapshot` itself (shared file) so the app and widget never drift.
        let cal = base.reportCalendar
        // SYS-11: `todaySpend` was computed when the app published the snapshot. If the calendar day has
        // since rolled over (and the app wasn't reopened to republish), that figure is a PRIOR day's spend
        // shown as "today". Emit a timeline whose entries zero out `todaySpend` once `updatedAt` is no
        // longer the same day, and add an entry at the next midnight so the widget flips automatically.
        var entries = [GhawaziEntry(date: now, snapshot: base.dayAdjusted(asOf: now))]
        let nextMidnight = cal.nextDate(after: now, matching: DateComponents(hour: 0, minute: 0, second: 0),
                                        matchingPolicy: .nextTime)
        if let midnight = nextMidnight {
            entries.append(GhawaziEntry(date: midnight, snapshot: base.dayAdjusted(asOf: midnight)))
        }
        // Refresh at the sooner of the next midnight or an hourly fallback (the app also push-updates via
        // WidgetCenter.reloadAllTimelines()).
        let refreshAt = min(nextMidnight ?? now.addingTimeInterval(3600), now.addingTimeInterval(3600))
        completion(Timeline(entries: entries, policy: .after(refreshAt)))
    }
}

// MARK: - Theme (flat deep Omani green; brand)

extension Color {
    /// #1E6F4C light / #3FA577 dark — flat, no gradient.
    static let ghawaziBrand = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.247, green: 0.647, blue: 0.467, alpha: 1)
            : UIColor(red: 0.118, green: 0.435, blue: 0.298, alpha: 1)
    })
}

private let stealthMask = "••••"

private func primaryDisplay(_ totals: [WidgetMoney], hidden: Bool, fallback: String) -> String {
    guard let first = totals.first else { return fallback }
    return hidden ? "\(first.currencyCode) \(stealthMask)" : first.display()
}

// J5-08: every balance/amount `Text` below also carries `.privacySensitive()`. Stealth mode
// (`isBalanceHidden`) is a user toggle inside the app; `.privacySensitive()` is the OS-level signal that
// redacts the text on a LOCKED Lock Screen / StandBy regardless of that toggle — the two are independent
// controls and both must be honored so figures never render in the clear before the device is unlocked.

// MARK: - Free widget view (balance + today)

struct SimpleBalanceView: View {
    let entry: GhawaziEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Balance")
                .font(.caption2).foregroundStyle(.secondary)
            Text(primaryDisplay(entry.snapshot.balance, hidden: entry.snapshot.isBalanceHidden,
                                fallback: String(localized: "Add an account to see your balance.")))
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .privacySensitive()
            if family != .systemSmall {
                Divider().padding(.vertical, 2)
                Text("Spent today")
                    .font(.caption2).foregroundStyle(.secondary)
                Text(entry.snapshot.todaySpend.isEmpty
                     ? String(localized: "Nothing spent yet today.")
                     : primaryDisplay(entry.snapshot.todaySpend, hidden: entry.snapshot.isBalanceHidden, fallback: "—"))
                    .font(.headline)
                    .foregroundStyle(Color.ghawaziBrand)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .privacySensitive()
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Multi-currency widget

struct AdvancedSpendView: View {
    let entry: GhawaziEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Balance").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text(entry.snapshot.scopeLabel).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(primaryDisplay(entry.snapshot.balance, hidden: entry.snapshot.isBalanceHidden,
                                fallback: String(localized: "Add an account to see your balance.")))
                .font(.title2.weight(.semibold)).minimumScaleFactor(0.6).lineLimit(1)
                .privacySensitive()
            // Extra per-currency balances (the "advanced" content a single primary figure can't show).
            ForEach(entry.snapshot.balance.dropFirst().prefix(2), id: \.self) { m in
                Text(entry.snapshot.isBalanceHidden ? "\(m.currencyCode) \(stealthMask)" : m.display())
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .privacySensitive()
            }
            Divider().padding(.vertical, 2)
            Text("Spent today").font(.caption2).foregroundStyle(.secondary)
            Text(entry.snapshot.todaySpend.isEmpty
                 ? String(localized: "Nothing spent yet today.")
                 : primaryDisplay(entry.snapshot.todaySpend, hidden: entry.snapshot.isBalanceHidden, fallback: "—"))
                .font(.headline).foregroundStyle(Color.ghawaziBrand).minimumScaleFactor(0.6).lineLimit(1)
                .privacySensitive()
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
