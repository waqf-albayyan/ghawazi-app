import WidgetKit
import SwiftUI

@main
struct GhawaziWidgetsBundle: WidgetBundle {
    var body: some Widget {
        SimpleBalanceWidget()
        AdvancedSpendWidget()
    }
}

/// Free: the selected-scope balance (+ today's spend on medium). Task 80 adds StandBy
/// (`.accessoryRectangular`) via the StandByOrHomeView dispatcher.
struct SimpleBalanceWidget: Widget {
    let kind = "GhawaziSimpleBalance"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GhawaziTimelineProvider()) { entry in
            StandByOrHomeView(entry: entry)
        }
        .configurationDisplayName("Balance")
        .description("Your balance and today's spend at a glance.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

/// Task 80 — render the tight StandBy accessory in `.accessoryRectangular`, the Home-Screen card otherwise.
struct StandByOrHomeView: View {
    let entry: GhawaziEntry
    @Environment(\.widgetFamily) private var family
    var body: some View {
        if family == .accessoryRectangular {
            StandByBalanceView(entry: entry)
        } else {
            SimpleBalanceView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
    }
}

/// Multi-currency balance and today’s spending.
struct AdvancedSpendWidget: Widget {
    let kind = "GhawaziAdvancedSpend"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: GhawaziTimelineProvider()) { entry in
            AdvancedSpendView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Spending")
        .description("Balance across currencies and today's spend.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}
