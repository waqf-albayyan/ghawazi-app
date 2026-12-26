// Task 24 — credit-card statement & due-date tracker. Reads the credit-card liabilities' statement /
// due-day metadata and renders the next due date with an urgency badge. Pure date math in
// `StatementTracker`; this view only presents it. Offline: nothing here touches the network.
import SwiftUI

struct StatementTrackerView: View {
    private let cards: [StatementCard]
    private let tracker = StatementTracker()

    /// A credit-card liability paired with its derived cycle.
    struct StatementCard: Identifiable {
        let liability: Liability
        let cycle: StatementCycle
        var id: UUID { liability.id }
    }

    init(liabilities: [Liability]) {
        self.cards = liabilities.compactMap { liability in
            guard liability.type == .creditCard, !liability.isSettled,
                  let statementDay = liability.statementDay, let dueDay = liability.dueDay else { return nil }
            let cycle = StatementCycle(
                statementDay: statementDay,
                dueDay: dueDay,
                currency: liability.remainingAmount.currency,
                statementBalance: liability.remainingAmount,
                minimumDue: liability.minimumPayment ?? .zero(in: liability.remainingAmount.currency)
            )
            return StatementCard(liability: liability, cycle: cycle)
        }
    }

    var body: some View {
        content
            .navigationTitle("Statements & Due Dates")
    }

    @ViewBuilder
    private var content: some View {
        if cards.isEmpty {
            ContentUnavailableView {
                Label("No tracked cards", systemImage: "creditcard")
            } description: {
                Text("Add a statement and due day to a credit card to track its payment dates.")
            }
        } else {
            List {
                ForEach(cards) { card in
                    statementRow(card)
                }
            }
            .muscatPage()
            .listStyle(.insetGrouped)
        }
    }

    private func statementRow(_ card: StatementCard) -> some View {
        let status = tracker.status(for: card.cycle)
        return VStack(alignment: .leading, spacing: ThemeTokens.spaceSM) {
            PlanningValueRow(icon: MuscatIcon(systemName: "creditcard", tone: .iris)) {
                Text(card.liability.name).font(ThemeTokens.fontBodyMedium)
            } value: {
                urgencyBadge(status.urgency, days: status.daysUntilDue)
            }
            PlanningValueRow {
                Text("Statement balance").font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            } value: {
                // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                CurrencyAmount(card.cycle.statementBalance, symbolHeight: 14).font(ThemeTokens.fontBodyMedium)
                    .foregroundStyle(ThemeTokens.selectedDebit).monospacedDigit()
            }
            PlanningValueRow {
                Text("Minimum due").font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            } value: {
                // ACC-08 + UX#12: locale digits + LTR-pinned amount.
                CurrencyAmount(card.cycle.minimumDue, symbolHeight: 14).font(ThemeTokens.fontBodyMedium).monospacedDigit()
            }
            PlanningValueRow {
                Text("Due").font(ThemeTokens.fontFootnote).foregroundStyle(ThemeTokens.textSecondary)
            } value: {
                Text(DisplayDate.abbreviated(status.nextDueDate, preference: FeatureFlags.persistedCalendar()))
                    .font(ThemeTokens.fontFootnote)
            }
        }
        .padding(.vertical, ThemeTokens.spaceXS)
    }

    private func urgencyBadge(_ urgency: StatementStatus.Urgency, days: Int) -> some View {
        let (text, color): (String, Color)
        switch urgency {
        case .overdue: (text, color) = (String(localized: "Past due"), ThemeTokens.semanticDebit)
        case .due:     (text, color) = (String(localized: "Due in \(days) days"), ThemeTokens.warningText)
        case .soon:    (text, color) = (String(localized: "Due in \(days) days"), ThemeTokens.warningText)
        case .ok:      (text, color) = (String(localized: "Due in \(days) days"), ThemeTokens.semanticCredit)
        }
        return Text(text)
            .font(ThemeTokens.fontCaption)
            .foregroundStyle(color)
            .padding(.horizontal, ThemeTokens.spaceSM)
            .padding(.vertical, ThemeTokens.spaceXS)
            .background(color.opacity(0.12), in: Capsule())
    }
}

#Preview("Statements") {
    NavigationStack {
        StatementTrackerView(liabilities: SampleData.liabilities)
    }
}
