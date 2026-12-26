// Task 80 — StandBy (`.accessoryRectangular`) balance view.
//
// StandBy shows the Lock Screen accessory family in landscape on charge. This renders the same App Group
// `WidgetSnapshot` the Home-Screen widgets use — balance + today's spend — in the tight rectangular slot,
// honoring stealth mode and the flat brand green. Registered by adding `.accessoryRectangular` to the
// SimpleBalanceWidget's supportedFamilies (sharedEdit), which needs the widget signing + App Group still
// pending from FB1-60. Compiles now; renders once registered.
//
// J5-08: the balance/spend `Text`s also carry `.privacySensitive()` — StandBy renders on a LOCKED Lock
// Screen, and without that modifier the amounts would show in the clear regardless of stealth mode.
import SwiftUI
import WidgetKit

struct StandByBalanceView: View {
    let entry: GhawaziEntry

    private var balanceText: String {
        guard let first = entry.snapshot.balance.first else {
            return String(localized: "No balance")
        }
        return entry.snapshot.isBalanceHidden ? "\(first.currencyCode) ••••" : first.display()
    }

    private var todayText: String {
        guard let first = entry.snapshot.todaySpend.first else {
            return String(localized: "Nothing spent today")
        }
        return entry.snapshot.isBalanceHidden ? "\(first.currencyCode) ••••" : first.display()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(String(localized: "Balance"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(entry.snapshot.scopeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(balanceText)
                .font(.headline)
                .foregroundStyle(.primary)
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .privacySensitive()
            Text("\(String(localized: "Spent today")): \(todayText)")
                .font(.caption2)
                .foregroundStyle(Color.ghawaziBrand)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
                .privacySensitive()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
